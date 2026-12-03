//! Dyno RPM/torque efficiency sweep (see dyno.md). Pure logic, time-driven, host-testable.
//! Forward direction only. Speed mode; torque target goes out as the speed-mode feedforward
//! (command bytes 0-1) and the dyno applies the actual load.

const std = @import("std");
const root = @import("root.zig");
const Frame = root.Frame;

pub const id = struct {
    pub const faults: u32 = 0x0AB; // Cascadia broadcast (offset 0x0A0)
    pub const motor_pos: u32 = 0x0A5;
    pub const current: u32 = 0x0A6;
    pub const voltage: u32 = 0x0A7;
    pub const torque: u32 = 0x0AC;
    pub const command: u32 = 0x0C0;
    pub const param_cmd: u32 = 0x0C1;
    pub const param_resp: u32 = 0x0C2;
    pub const result: u32 = 0x0D4; // ours; 0x0D3 is the precharge info frame
    pub const start: u32 = 0x0D5; // ours; data[0] = 1 start, 0 abort
};

const break_speed_addr: u16 = 127;
const break_speed_rpm: i16 = 6000;
const param_retry_ms = 100;
const param_timeout_ms = 2_000;
const settle_timeout_ms = 5_000;
const stale_ms = 1_000;
const dwell_ms: u32 = 2_000;
const dwell_80nm_ms: u32 = 10_000;
const tol_floor_t10 = 10; // 1 Nm; 10% of 0 Nm is 0 and would never settle

pub const rpms = blk: {
    var a: [29]i16 = undefined;
    for (0..10) |i| a[i] = @intCast(i * 50); // 0..450 step 50
    for (0..19) |i| a[10 + i] = @intCast(500 + i * 300); // 500..5900 step 300
    break :blk a;
};
// range(0,20,4) ++ range(20,150,20); step 20 so 80 Nm is on the grid
pub const torques = [_]i16{ 0, 4, 8, 12, 16, 20, 40, 60, 80, 100, 120, 140 };
pub const point_count: u16 = rpms.len * torques.len;

pub const Phase = enum {
    idle,
    writing,
    verifying,
    settling,
    dwelling,
    finishing,
    done,
    aborted,

    fn active(self: Phase) bool {
        return switch (self) {
            .writing, .verifying, .settling, .dwelling, .finishing => true,
            else => false,
        };
    }
};
pub const Status = enum(u8) { ok, unreached, done, param, stale, inverter_fault, precharge, host };

pub const Out = struct { cmd: ?Frame = null, aux: ?Frame = null };

fn frame(frame_id: u32) Frame {
    return .{ .id = frame_id, .kind = .standard, .dlc = 8, .data = @splat(0) };
}

fn put16(f: *Frame, off: usize, v: i16) void {
    std.mem.writeInt(i16, f.data[off..][0..2], v, .little);
}

fn get16(f: Frame, off: usize) i16 {
    return std.mem.readInt(i16, f.data[off..][0..2], .little);
}

pub fn commandFrame(torque_nm: i16, rpm: i16, enable: bool) Frame {
    var f = frame(id.command);
    put16(&f, 0, torque_nm * 10);
    put16(&f, 2, rpm);
    f.data[4] = 1; // forward
    f.data[5] = (if (enable) @as(u8, 1) else 0) | 0b100; // inverter enable | speed mode enable
    return f;
}

pub fn paramFrame(addr: u16, write: bool, value: i16) Frame {
    var f = frame(id.param_cmd);
    std.mem.writeInt(u16, f.data[0..2], addr, .little);
    f.data[2] = @intFromBool(write);
    put16(&f, 4, value);
    return f;
}

/// Efficiency in per-mille. Mechanical W = T10/10 * rpm * 2pi/60, electrical W = V10/10 * I10/10.
pub fn efficiencyPermille(t10: i64, rpm: i64, v10: i64, amp10: i64) u16 {
    const elec = v10 * amp10;
    if (elec <= 0 or t10 <= 0 or rpm <= 0) return 0;
    return @intCast(@min(@divTrunc(t10 * rpm * 10472, elec * 10), std.math.maxInt(u16)));
}

/// [0,1] rpm cmd, [2] torque cmd (Nm), [3] status, [4,5] torque fb (Nm*10), [6,7] efficiency per-mille. All LE.
pub fn resultFrame(rpm: i16, torque_nm: i16, status: Status, torque_fb: i16, eff: u16) Frame {
    var f = frame(id.result);
    put16(&f, 0, rpm);
    f.data[2] = @intCast(torque_nm);
    f.data[3] = @intFromEnum(status);
    put16(&f, 4, torque_fb);
    std.mem.writeInt(u16, f.data[6..8], eff, .little);
    return f;
}

pub const Sweep = struct {
    phase: Phase = .idle,
    point: u16 = 0,
    phase_ms: u32 = 0,
    tx_ms: u32 = 0,
    start_req: bool = false,
    abort_req: bool = false,
    reached: bool = true,
    result: ?Frame = null,
    // latest broadcast values; seen[] holds their arrival times
    rpm: i16 = 0,
    torque_fb: i16 = 0,
    volts: i16 = 0,
    amps: i16 = 0,
    seen: [4]u32 = @splat(0),
    sum: [4]i64 = @splat(0),
    n: u32 = 0,
    param_ok: bool = false,
    param_value: i16 = 0,
    param_seen: bool = false,

    pub fn ingest(self: *Sweep, f: Frame, now: u32) void {
        if (f.remote or f.kind != .standard or (f.dlc < 8 and f.id != id.start)) return;
        switch (f.id) {
            id.motor_pos => self.store(0, &self.rpm, get16(f, 2), now),
            id.torque => self.store(1, &self.torque_fb, get16(f, 2), now),
            id.voltage => self.store(2, &self.volts, get16(f, 0), now),
            id.current => self.store(3, &self.amps, get16(f, 6), now),
            id.faults => if (self.phase.active() and !std.mem.allEqual(u8, f.data[0..8], 0))
                self.abort(.inverter_fault),
            id.param_resp => if (std.mem.readInt(u16, f.data[0..2], .little) == break_speed_addr) {
                self.param_ok = f.data[2] == 1;
                self.param_value = get16(f, 4);
                self.param_seen = true;
            },
            id.start => if (f.dlc >= 1) {
                if (f.data[0] == 1) self.start_req = true else self.abort_req = true;
            },
            else => {},
        }
    }

    fn store(self: *Sweep, slot: usize, dst: *i16, v: i16, now: u32) void {
        dst.* = v;
        self.seen[slot] = now;
    }

    /// `allowed` = precharge complete. Returns frames to send this tick.
    pub fn tick(self: *Sweep, now: u32, allowed: bool) Out {
        var out = Out{};
        const start = self.start_req;
        self.start_req = false;
        if (self.abort_req) {
            self.abort_req = false;
            self.abort(.host);
        }
        if (!allowed) self.abort(.precharge);
        if (start and allowed and !self.phase.active()) self.begin(now);

        switch (self.phase) {
            .idle => return out,
            .writing, .verifying => {
                if (elapsed(now, self.phase_ms) >= param_timeout_ms) {
                    self.abort(.param);
                } else if (self.param_seen and self.phase == .writing and self.param_ok) {
                    self.enter(.verifying, now);
                } else if (self.param_seen and self.phase == .verifying) {
                    if (self.param_value == break_speed_rpm) self.enter(.settling, now) else self.abort(.param);
                } else if (elapsed(now, self.tx_ms) >= param_retry_ms or self.tx_ms == self.phase_ms) {
                    self.tx_ms = now;
                    out.aux = paramFrame(break_speed_addr, self.phase == .writing, break_speed_rpm);
                }
            },
            .settling, .dwelling => {
                for (self.seen) |t| if (elapsed(now, t) >= stale_ms) self.abort(.stale);
                if (self.phase == .settling) self.settle(now) else self.dwell(now);
            },
            .finishing => {
                self.result = resultFrame(0, 0, .done, 0, 0);
                self.phase = .done;
            },
            .done, .aborted => {},
        }

        const run = self.phase == .settling or self.phase == .dwelling;
        out.cmd = commandFrame(if (run) torques[self.point % torques.len] else 0, if (run) rpms[self.point / torques.len] else 0, run);
        if (self.result) |r| out.aux = r;
        self.result = null;
        return out;
    }

    fn settle(self: *Sweep, now: u32) void {
        const want: i32 = @as(i32, torques[self.point % torques.len]) * 10;
        const tol = @max(@divTrunc(want, 10), tol_floor_t10);
        if (@as(i32, @intCast(@abs(@as(i32, self.torque_fb) - want))) <= tol) {
            self.enter(.dwelling, now);
        } else if (elapsed(now, self.phase_ms) >= settle_timeout_ms) {
            self.reached = false; // skeleton: cannot achieve this rpm/torque combination
            self.enter(.dwelling, now);
        }
    }

    fn dwell(self: *Sweep, now: u32) void {
        const nm = torques[self.point % torques.len];
        for ([_]i16{ self.rpm, self.torque_fb, self.volts, self.amps }, 0..) |v, i| self.sum[i] += v;
        self.n += 1;
        if (elapsed(now, self.phase_ms) < (if (nm == 80) dwell_80nm_ms else dwell_ms)) return;

        const n: i64 = self.n;
        const t = @divTrunc(self.sum[1], n);
        const eff = efficiencyPermille(t, @divTrunc(self.sum[0], n), @divTrunc(self.sum[2], n), @divTrunc(self.sum[3], n));
        self.result = resultFrame(rpms[self.point / torques.len], nm, if (self.reached) .ok else .unreached, @intCast(t), eff);
        self.point += 1;
        self.reached = true;
        if (self.point == point_count) {
            self.point = 0;
            self.phase = .finishing;
        } else self.enter(.settling, now);
    }

    fn begin(self: *Sweep, now: u32) void {
        self.point = 0;
        self.reached = true;
        self.param_seen = false;
        self.seen = @splat(now); // grace period for first broadcasts
        self.enter(.writing, now);
    }

    fn enter(self: *Sweep, phase: Phase, now: u32) void {
        self.phase = phase;
        self.phase_ms = now;
        self.tx_ms = now;
        self.param_seen = false;
        self.sum = @splat(0);
        self.n = 0;
    }

    fn abort(self: *Sweep, why: Status) void {
        if (!self.phase.active()) return;
        self.result = resultFrame(rpms[self.point / torques.len], torques[self.point % torques.len], why, self.torque_fb, 0);
        self.phase = .aborted;
    }
};

fn elapsed(now: u32, then: u32) u32 {
    return now -% then;
}
