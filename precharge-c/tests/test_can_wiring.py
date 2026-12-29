"""Run with python3 tests/test_can_wiring.py from precharge-c; requires a host C compiler.

Extracts the real CAN decode/encode functions from Core/Src/main.c (so they are tested as
written, not re-implemented) and runs them against frames laid out per can/rfr.dbc.
"""

import subprocess
import tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]
main_c = (root / "Core/Src/main.c").read_text()
main_h = (root / "Core/Inc/main.h").read_text()


def between(text: str, start: str, end: str) -> str:
    """Return text from the first `start` up to (not including) the next `end`."""
    begin = text.index(start)
    return text[begin : text.index(end, begin)]


types = between(main_h, "/* USER CODE BEGIN ET */", "/* USER CODE END ET */")
config = between(main_c, "static const ProtocolConfig BASE_CONFIG = {", "};") + "};"
config = config.replace(".ready = false", ".ready = true")
decode = between(main_c, "bool matchSpec(", "void controllerTick(")
info = between(main_c, "Frame infoFrame(", "/* USER CODE END 4 */")

harness = (
    r"""
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include "rfr_can.h"
"""
    + types
    + r"""
uint32_t elapsed(uint32_t now, uint32_t then);
"""
    + config
    + decode
    + info
    + r"""
static Controller fresh(void) {
    Controller c;
    memset(&c, 0, sizeof c);
    c.config = BASE_CONFIG;
    c.state = WAITING_FOR_BMS;
    c.fault = NONE;
    return c;
}
static Frame bms(uint16_t raw, uint8_t cart, uint8_t dlc) {
    Frame f = {.id = 0x6B1, .kind = STANDARD, .dlc = dlc};
    f.data[2] = (uint8_t)(raw >> 8);
    f.data[3] = (uint8_t)raw;
    f.data[5] = cart;
    return f;
}
static Frame inverter(uint16_t raw, uint8_t dlc) {
    Frame f = {.id = 0x0A7, .kind = STANDARD, .dlc = dlc};
    f.data[0] = (uint8_t)raw;
    f.data[1] = (uint8_t)(raw >> 8);
    return f;
}

int main(void) {
    /* 390 V pack (raw 3900 at 0.1 V/bit) in the car, then three inverter frames at 351 V. */
    Controller c = fresh();
    Frame f = bms(3900, 1, 6);
    ingestController(&c, &f, 100);
    assert(c.fault == NONE && c.state == PRECHARGING && c.bms.valid && c.bms.value == 390);
    for (int i = 0; i < 3; i++) {
        f = inverter(3510, 2);
        ingestController(&c, &f, 200 + i);
    }
    assert(c.fault == NONE && c.state == COMPLETE && c.inverter.value == 351);

    /* Reply frame: status complete, bms 390 = 0x0186, inverter 351 = 0x015F, big-endian. */
    Frame out = infoFrame(&c);
    assert(out.id == 0x0D3 && out.kind == STANDARD && out.dlc == 5);
    const uint8_t expect[5] = {7, 0x01, 0x86, 0x01, 0x5F};
    assert(memcmp(out.data, expect, 5) == 0);

    /* On the cart while waiting means precharge is skipped. */
    c = fresh();
    f = bms(0, 0, 6);
    ingestController(&c, &f, 0);
    assert(c.state == COMPLETE && c.fault == NONE);

    /* Cart flag must be 0 or 1. */
    c = fresh();
    f = bms(3900, 2, 6);
    ingestController(&c, &f, 0);
    assert(c.fault == MALFORMED_FRAME);

    /* Short frames and remote frames are malformed, never decoded. */
    c = fresh();
    f = bms(3900, 1, 5);
    ingestController(&c, &f, 0);
    assert(c.fault == MALFORMED_FRAME);
    c = fresh();
    f = bms(3900, 1, 6);
    ingestController(&c, &f, 0);
    f = inverter(3510, 1);
    ingestController(&c, &f, 1);
    assert(c.fault == MALFORMED_FRAME);
    c = fresh();
    f = bms(3900, 1, 6);
    f.remote = true;
    uint32_t value;
    assert(decodeVoltage(&f, BASE_CONFIG.bms, &value) == REMOTE_FRAME);

    /* Implausible voltage (460 V > 450 V max). */
    c = fresh();
    f = bms(4600, 1, 6);
    ingestController(&c, &f, 0);
    assert(c.fault == IMPLAUSIBLE_VOLTAGE);

    /* Fault status is passed through. */
    out = infoFrame(&c);
    assert(out.data[0] == IMPLAUSIBLE_VOLTAGE);
    return 0;
}
"""
)

with tempfile.TemporaryDirectory() as directory:
    path = Path(directory)
    (path / "test.c").write_text(harness)
    subprocess.run(
        [
            "cc",
            "-std=gnu11",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-I",
            str(root / "Core/Inc"),
            str(path / "test.c"),
            str(root / "Core/Src/rfr_can.c"),
            "-o",
            str(path / "test"),
        ],
        check=True,
    )
    subprocess.run([str(path / "test")], check=True)
print(
    "PASS: BMS/inverter decode, cart flag, short/remote/implausible frames, info frame bytes"
)
