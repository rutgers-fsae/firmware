"""Check rfr.dbc against the byte layouts used by scripts/precharge_can_sim.py and precharge-c."""

import sys
from pathlib import Path

import cantools  # ty: ignore[unresolved-import]  # run via: uv run --with cantools

root = Path(__file__).resolve().parent
sys.path.insert(0, str(root.parent / "scripts"))
from precharge_can_sim import (  # noqa: E402  # ty: ignore[unresolved-import]
    bms_data,
    inverter_data,
)

db = cantools.database.load_file(root / "rfr.dbc")

# BMS: layout only (raw word), scale is flagged in the DBC comment.
raw = {"PackVoltage": 390, "OnCartFlag": 0}
assert db.get_message_by_name("BMS_Status").encode(raw, scaling=False) == bms_data(
    390, on_cart=True
)
assert db.get_message_by_name("BMS_Status").encode(
    {"PackVoltage": 390, "OnCartFlag": 1}, scaling=False
) == bms_data(390)

# Inverter: 0.1 V/bit little-endian, matches the sim exactly.
assert db.get_message_by_name("INV_DcBusVoltage").encode(
    {"DcBusVoltage": 390.0}
) == inverter_data(390)

# Precharge info: mirrors infoFrame() in precharge-c/Core/Src/main.c (status 7, bms 390, inverter 388).
info = db.get_message_by_name("PRECHARGE_Info").encode(
    {"Status": 7, "BmsVoltage": 390, "InverterVoltage": 388}
)
assert info == bytes([7, 0x01, 0x86, 0x01, 0x84]), info.hex()


# Temp sensor frames, byte-for-byte as built by the original hand-written CAN_Send* functions.
def checksum(data: bytes) -> int:
    return (sum(data[:7]) + 65) % 256


temps = [1, 2, 3, 4, 5, 6, 7]
channels = db.get_message_by_name("DAQ_ChannelTemps")
signals = {f"Temp{i}": t for i, t in enumerate(temps)}
expected = bytes(temps) + bytes([checksum(bytes(temps))])
assert channels.encode({**signals, "Checksum": checksum(bytes(temps))}) == expected
assert (
    expected[7] == 93
)  # also asserted by rfr26-tempSensor/tests/test_channel_temps.py
assert channels.is_extended_frame and channels.frame_id == 1

stats = db.get_message_by_name("TEMP_BmsStats")
body = bytes([0, 18, 35, 5, 1, 1, 0])
encoded = stats.encode(
    {
        "ModuleNumber": 0,
        "LowestTemp": 18,
        "HighestTemp": 35,
        "MaxChannel": 5,
        "Const4": 1,
        "Const5": 1,
        "Const6": 0,
        "Checksum": checksum(body),
    }
)
assert encoded == body + bytes([checksum(body)])
assert stats.is_extended_frame and stats.frame_id == 0x1839F380

print("ok")
