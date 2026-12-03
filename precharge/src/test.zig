const std = @import("std");
const logic = @import("root.zig");

fn testConfig() logic.ProtocolConfig {
    var config = logic.base_config;
    config.ready = true;
    config.bms = .{ .id = 0x100, .kind = .standard, .offset = 1, .width = .two, .endian = .big };
    config.inverter = .{ .id = 0x101, .kind = .standard, .offset = 1, .width = .two, .endian = .big };
    config.min_voltage = 100;
    config.max_voltage = 1_000;
    config.freshness_timeout_ms = 1_000;
    config.precharge_timeout_ms = 10_000;
    return config;
}

fn testFrame(id: u32, value: u16) logic.Frame {
    var frame = logic.Frame{ .id = id, .kind = .standard, .dlc = 3, .data = @splat(0) };
    std.mem.writeInt(u16, frame.data[1..3], value, .big);
    return frame;
}

test "base configuration is enabled" {
    const controller = logic.Controller.init(logic.base_config, 0);
    try std.testing.expectEqual(logic.State.waiting_for_bms, controller.state);
    try std.testing.expectEqual(@as(?logic.Fault, null), controller.fault);
}

test "fault codes and voltages map to the info CAN frame" {
    try std.testing.expectEqual(@as(u8, 1), @intFromEnum(logic.Fault.stale_bms));
    try std.testing.expectEqual(@as(u8, 2), @intFromEnum(logic.Fault.stale_inverter));
    try std.testing.expectEqual(@as(u8, 3), @intFromEnum(logic.Fault.configuration));
    try std.testing.expectEqual(@as(u8, 4), @intFromEnum(logic.Fault.malformed_frame));
    try std.testing.expectEqual(@as(u8, 5), @intFromEnum(logic.Fault.implausible_voltage));
    try std.testing.expectEqual(@as(u8, 6), @intFromEnum(logic.Fault.timeout));

    var controller = logic.Controller.init(testConfig(), 0);
    controller.ingest(testFrame(0x100, 500), 0);
    controller.ingest(testFrame(0x101, 450), 1);
    controller.tick(1_000);
    const frame = logic.infoFrame(controller);
    try std.testing.expectEqual(@as(u32, 0x0D3), frame.id);
    try std.testing.expectEqual(logic.FrameKind.standard, frame.kind);
    try std.testing.expectEqual(@as(u4, 5), frame.dlc);
    try std.testing.expectEqual(@as(u8, 1), frame.data[0]);
    try std.testing.expectEqual(@as(u16, 500), std.mem.readInt(u16, frame.data[1..3], .big));
    try std.testing.expectEqual(@as(u16, 450), std.mem.readInt(u16, frame.data[3..5], .big));
}

test "decode validates frame and payload" {
    const config = testConfig();
    try std.testing.expectEqual(@as(u32, 500), try logic.decodeVoltage(testFrame(0x100, 500), config.bms));
    var short = testFrame(0x100, 500);
    short.dlc = 2;
    try std.testing.expectError(error.PayloadTooShort, logic.decodeVoltage(short, config.bms));
    var remote = testFrame(0x100, 500);
    remote.remote = true;
    try std.testing.expectError(error.RemoteFrame, logic.decodeVoltage(remote, config.bms));
}

test "cart detection is optional and validates payload" {
    const config = testConfig();
    try std.testing.expect(!try logic.checkCart(testFrame(0x100, 500), config.bms));

    var cart_spec = config.bms;
    cart_spec.cartOffset = 5;
    var cart_frame = testFrame(0x100, 500);
    try std.testing.expectError(error.PayloadTooShort, logic.checkCart(cart_frame, cart_spec));
    cart_frame.dlc = 6;
    cart_frame.data[5] = 0;
    try std.testing.expect(try logic.checkCart(cart_frame, cart_spec));
    cart_frame.data[5] = 1;
    try std.testing.expect(!try logic.checkCart(cart_frame, cart_spec));
    cart_frame.data[5] = 2;
    try std.testing.expectError(error.InvalidCartFlag, logic.checkCart(cart_frame, cart_spec));
}

test "invalid configuration latches safe fault" {
    var config = testConfig();
    config.qualifying_samples = 0;
    var controller = logic.Controller.init(config, 0);
    try std.testing.expectEqual(logic.Fault.configuration, controller.fault.?);

    config = testConfig();
    config.bms.divisor = 0;
    controller = logic.Controller.init(config, 0);
    try std.testing.expectEqual(logic.Fault.configuration, controller.fault.?);

    config = testConfig();
    config.bms.id = 0x800;
    controller = logic.Controller.init(config, 0);
    try std.testing.expectEqual(logic.Fault.configuration, controller.fault.?);

    config = testConfig();
    config.inverter.id = config.bms.id;
    controller = logic.Controller.init(config, 0);
    try std.testing.expectEqual(logic.Fault.configuration, controller.fault.?);

    config = testConfig();
    config.max_voltage = std.math.maxInt(u16) + 1;
    controller = logic.Controller.init(config, 0);
    try std.testing.expectEqual(logic.Fault.configuration, controller.fault.?);
}

test "three fresh samples complete precharge" {
    var controller = logic.Controller.init(testConfig(), 0);
    controller.ingest(testFrame(0x100, 500), 10);
    controller.ingest(testFrame(0x101, 449), 20);
    try std.testing.expectEqual(@as(u8, 0), controller.consecutive_qualifying);
    controller.ingest(testFrame(0x101, 450), 30);
    controller.ingest(testFrame(0x101, 460), 40);
    try std.testing.expectEqual(logic.State.precharging, controller.state);
    controller.ingest(testFrame(0x101, 470), 50);
    try std.testing.expectEqual(logic.State.complete, controller.state);
}

test "non-qualifying sample resets sequence" {
    var controller = logic.Controller.init(testConfig(), 0);
    controller.ingest(testFrame(0x100, 500), 0);
    controller.ingest(testFrame(0x101, 450), 10);
    controller.ingest(testFrame(0x101, 440), 20);
    controller.ingest(testFrame(0x101, 450), 30);
    controller.ingest(testFrame(0x101, 450), 40);
    try std.testing.expectEqual(logic.State.precharging, controller.state);
}

test "stale BMS data and total timeout latch faults" {
    var stale = logic.Controller.init(testConfig(), 0);
    stale.ingest(testFrame(0x100, 500), 0);
    stale.tick(1_000);
    try std.testing.expectEqual(logic.Fault.stale_bms, stale.fault.?);

    var timeout_config = testConfig();
    timeout_config.freshness_timeout_ms = 20_000;
    var timed_out = logic.Controller.init(timeout_config, 0);
    timed_out.tick(10_000);
    try std.testing.expectEqual(logic.Fault.timeout, timed_out.fault.?);
}

test "missing inverter data becomes stale even while BMS updates" {
    var controller = logic.Controller.init(testConfig(), 0);
    controller.ingest(testFrame(0x100, 500), 100);
    controller.ingest(testFrame(0x100, 500), 1_000);
    controller.tick(1_100);
    try std.testing.expectEqual(logic.Fault.stale_inverter, controller.fault.?);
}

test "malformed and implausible matching frames latch faults" {
    var malformed = logic.Controller.init(testConfig(), 0);
    var short = testFrame(0x100, 500);
    short.dlc = 1;
    malformed.ingest(short, 0);
    try std.testing.expectEqual(logic.Fault.malformed_frame, malformed.fault.?);

    var implausible = logic.Controller.init(testConfig(), 0);
    implausible.ingest(testFrame(0x100, 99), 0);
    try std.testing.expectEqual(logic.Fault.implausible_voltage, implausible.fault.?);
}

const sweep = @import("sweep.zig");

fn feed(s: *sweep.Sweep, now: u32, rpm: i16, torque_fb: i16, v10: i16, amp10: i16) void {
    var f = logic.Frame{ .id = sweep.id.motor_pos, .kind = .standard, .dlc = 8, .data = @splat(0) };
    std.mem.writeInt(i16, f.data[2..4], rpm, .little);
    s.ingest(f, now);
    f.id = sweep.id.torque;
    std.mem.writeInt(i16, f.data[2..4], torque_fb, .little);
    s.ingest(f, now);
    f.id = sweep.id.voltage;
    std.mem.writeInt(i16, f.data[0..2], v10, .little);
    s.ingest(f, now);
    f.id = sweep.id.current;
    std.mem.writeInt(i16, f.data[0..2], 0, .little);
    std.mem.writeInt(i16, f.data[6..8], amp10, .little);
    s.ingest(f, now);
}

fn paramResp(s: *sweep.Sweep, now: u32, write: bool, value: i16) void {
    var f = logic.Frame{ .id = sweep.id.param_resp, .kind = .standard, .dlc = 8, .data = @splat(0) };
    std.mem.writeInt(u16, f.data[0..2], 127, .little);
    f.data[2] = @intFromBool(write);
    std.mem.writeInt(i16, f.data[4..6], value, .little);
    s.ingest(f, now);
}

fn startFrame(v: u8) logic.Frame {
    return .{ .id = sweep.id.start, .kind = .standard, .dlc = 1, .data = .{ v, 0, 0, 0, 0, 0, 0, 0 } };
}

test "sweep grid matches dyno.md and includes 80 Nm" {
    try std.testing.expectEqual(@as(usize, 29), sweep.rpms.len);
    try std.testing.expectEqual(@as(i16, 450), sweep.rpms[9]);
    try std.testing.expectEqual(@as(i16, 500), sweep.rpms[10]);
    try std.testing.expectEqual(@as(i16, 5900), sweep.rpms[28]);
    try std.testing.expect(std.mem.indexOfScalar(i16, &sweep.torques, 80) != null);
}

test "frames match the Cascadia manual example" {
    // 500 RPM, speed mode, enabled: 0,0,F4,01,01,05,0,0 (manual's 44 01 example uses 30 Nm)
    const f = sweep.commandFrame(30, 500, true);
    try std.testing.expectEqualSlices(u8, &.{ 44, 1, 244, 1, 1, 5, 0, 0 }, &f.data);
    const p = sweep.paramFrame(127, true, 6000);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 1, 0, 0x70, 0x17, 0, 0 }, &p.data);
}

test "efficiency math" {
    // 10 Nm @ 1000 rpm = 1047 W; 400 V * 30 A = 12 kW -> ~87 per-mille
    try std.testing.expectEqual(@as(u16, 87), sweep.efficiencyPermille(100, 1000, 4000, 300));
    try std.testing.expectEqual(@as(u16, 0), sweep.efficiencyPermille(-100, 1000, 4000, 300));
}

test "sweep writes break speed, runs points, 0 Nm settles, 80 Nm dwells 10 s, abort on fault" {
    var s = sweep.Sweep{};
    var now: u32 = 0;
    s.ingest(startFrame(1), now);

    // writes param, aux frame is the write; wait for ack
    var out = s.tick(now, true);
    try std.testing.expectEqual(sweep.Phase.writing, s.phase);
    try std.testing.expectEqual(@as(u32, sweep.id.param_cmd), out.aux.?.id);
    try std.testing.expectEqual(@as(u8, 0), out.cmd.?.data[5] & 1); // inverter disabled
    paramResp(&s, now, true, 6000);
    now += 5;
    _ = s.tick(now, true);
    try std.testing.expectEqual(sweep.Phase.verifying, s.phase);
    paramResp(&s, now, false, 6000);
    now += 5;
    _ = s.tick(now, true);
    try std.testing.expectEqual(sweep.Phase.settling, s.phase);

    // point 0 = 0 rpm / 0 Nm: feedback within 1 Nm floor settles immediately
    feed(&s, now, 0, 3, 4000, 300);
    now += 5;
    out = s.tick(now, true);
    try std.testing.expectEqual(sweep.Phase.dwelling, s.phase);
    try std.testing.expectEqual(@as(u8, 1), out.cmd.?.data[5] & 1);

    // 2 s dwell then a result frame
    var result: ?logic.Frame = null;
    while (result == null) {
        now += 5;
        feed(&s, now, 0, 3, 4000, 300);
        result = s.tick(now, true).aux;
        try std.testing.expect(now < 4_000);
    }
    try std.testing.expectEqual(@as(u8, 0), result.?.data[3]); // ok
    try std.testing.expectEqual(sweep.Phase.settling, s.phase);

    // unreachable torque: feedback stays 0 while 4 Nm requested -> 5 s timeout then flagged
    result = null;
    const t0 = now;
    while (result == null) {
        now += 5;
        feed(&s, now, 0, 0, 4000, 300);
        result = s.tick(now, true).aux;
        try std.testing.expect(now - t0 < 9_000);
    }
    try std.testing.expectEqual(@as(u8, 1), result.?.data[3]); // unreached
    try std.testing.expect(now - t0 >= 7_000); // 5 s settle + 2 s dwell

    // inverter fault aborts and disables
    var fault = logic.Frame{ .id = sweep.id.faults, .kind = .standard, .dlc = 8, .data = @splat(0) };
    fault.data[4] = 1;
    s.ingest(fault, now);
    now += 5;
    out = s.tick(now, true);
    try std.testing.expectEqual(sweep.Phase.aborted, s.phase);
    try std.testing.expectEqual(@as(u8, @intFromEnum(sweep.Status.inverter_fault)), out.aux.?.data[3]);
    try std.testing.expectEqual(@as(u8, 0), out.cmd.?.data[5] & 1);
}

test "sweep refuses to start before precharge completes and aborts if it drops" {
    var s = sweep.Sweep{};
    s.ingest(startFrame(1), 0);
    _ = s.tick(0, false);
    try std.testing.expectEqual(sweep.Phase.idle, s.phase);

    s.ingest(startFrame(1), 5);
    _ = s.tick(5, true);
    try std.testing.expectEqual(sweep.Phase.writing, s.phase);
    _ = s.tick(10, false);
    try std.testing.expectEqual(sweep.Phase.aborted, s.phase);
}

test "bad break-speed readback aborts" {
    var s = sweep.Sweep{};
    s.ingest(startFrame(1), 0);
    _ = s.tick(0, true);
    paramResp(&s, 0, true, 6000);
    _ = s.tick(5, true);
    paramResp(&s, 5, false, 5000);
    const out = s.tick(10, true);
    try std.testing.expectEqual(sweep.Phase.aborted, s.phase);
    try std.testing.expectEqual(@as(u8, @intFromEnum(sweep.Status.param)), out.aux.?.data[3]);
}
