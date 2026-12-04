# zigesis

Sega Genesis / Mega Drive emulator in Zig 0.17.1; the 68000 and Z80 cores are
packages (z68k, z80), so CPU fixes land there, not here.

- `zig build test` is the gate: unit tests, `tools/lint.zig`, and the headless
  frame/audio-hash suite. `zig build vdpfifo -Doptimize=ReleaseFast` is the VDP
  conformance gate. A moved pin is re-pinned only with the reason it moved.
- `tools/fetch_test_roms.sh` and `tools/fetch_ym_reference.sh` fetch what the
  ROM and Nuked-OPN2 suites need; without them those suites skip.
