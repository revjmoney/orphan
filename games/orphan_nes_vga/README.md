# NES with VGA out and I2S sound (orphan_nes_vga)

> [!WARNING]
> **Not tested with a real monitor, a real DAC or a real NES pad yet.** What is tested: timing, every picture dot and
> every sound sample, by a fake monitor and a fake DAC inside the FPGA, with the header pins switched off.

A separate build of the NES core. The plain `orphan_nes` is unchanged; the page and the ORPHAN Remote keep working.

## Wiring (pin numbers are the 2 x 9 hashboard headers')

**Disconnect every hashboard, and anything else on J3, J6 and J8 (the radio's antenna parts, for example).**

| VGA socket pin | Header |
|---|---|
| 1 red | J6 pin 5 through 470 ohm, J6 pin 11 through 1 kohm |
| 2 green | J6 pin 12 through 470 ohm, J6 pin 15 through 1 kohm |
| 3 blue | J8 pin 5 through 470 ohm, J8 pin 11 through 1 kohm |
| 13 HSYNC | J8 pin 12 through 100 ohm |
| 14 VSYNC | J8 pin 15 through 100 ohm |
| 5, 6, 7, 8, 10 | GND (header pin 1) |

| PCM5102A board | Header J3 (solder a 2 x 9, 2.54 mm header: stock boards have none there) |
|---|---|
| BCK / DIN / LCK | J3 pin 11 / 12 / 15 |
| SCK | J3 pin 5 or GND (this core holds J3 pin 5 low; the Radio and Synth send a clock there, so if you share the DAC with them wire it one way only, see docs/headers.md) |
| VIN / GND | J3 pin 16 (3.3 V) / J3 pin 13 |

NES pad: the usual adapter (`adapter.svg`), on **J7** (pad 1) and J9 (pad 2) by default. Any two of J1, J2, J4, J5, J7,
J9: `ORPHAN_NES_PADS=7,1` or /etc/orphan/nespads. J3, J6 and J8 are refused.

## Switching it on

All VGA and sound pins float until you say so: `echo vga,dac > /etc/orphan/video` (or `vga`, or `dac`), then
`ardzy load orphan_nes_vga`. A connector listed in /etc/orphan/nespads-never is never driven, the FPGA checks that too.
**Unplug the VGA and DAC boards before loading any other core.**

## Testing without a monitor

    python3 vgamon.py --check                  # 11 checks, inside the chip (the pins may be off)
    python3 vgamon.py --pins --check           # the same at the header pins (they must be on)
    python3 vgamon.py [--cyd <remote's IP>]    # live picture at http://<board>:8010 and on an ORPHAN Remote

It measures with the board's 100 MHz clock and finds the picture from the syncs alone, like a monitor. It can not see
voltages, so resistors, cables and sockets are not covered.

## How it works

640 x 480, 31.42 kHz, 59.96 Hz from the console's own clock. The NES picture is 512 x 480, its 64 colours drawn with
2 bits per channel and a fixed 2 x 2 dither. The console waits for the monitor at every frame end (cache miss time is
caught up), so there is no tearing. Made by `make_nes_vga.py` from `orphan_nes`; benches: `sim/tb_nes_vga.v`, `sim/tb_i2s.v`.
