# Fixture: CXP signal values

`values.vcd`, for WaveCrux's answer to a CXP `request_signal_values`
(`test/services/remote/cxp/cxp_signal_values_test.dart`).

## Where it came from

- **Written by:** hand, on 2026-12-30, for these tests. No simulator wrote
  it; every line is in the file as shown.
- **License:** Apache-2.0, as the rest of this repository.

## The trace

A testbench `tb` with a clock and two scopes below it. `tb.dut` holds an
8-bit `data`, a 4-bit `bus`, a 1-bit `q`, an 8-bit `short` and a real
`level`; `tb.other` holds a second 1-bit `q`, so a request naming `q` by its
last segment alone would have two candidates. The timescale is 1 ns and the
last time stamp is `#30`.

## What the tests take from it, and from where

Every expected value is read from the file's own lines and written out by
the rules of the CXP specification §9.14.1 (bits grouped from the least
significant, a group all `z` is `z`, any other group holding `x` or `z` is
`x`), not from the code under test:

- `#0`: `data` is `b10100101`: hex `a5`, octal `245` (`10 100 101`),
  unsigned 165, signed -91 (165 - 256). `bus` is `bzzzz`: hex `z`, state
  `z`. `tb.dut.q` is `x`: state `x`. `short` is `b1`, which the VCD format
  (IEEE 1364 §18.2.3.7) extends on the left with `0` to `00000001`: hex
  `01`. `level` is a real: `unavailable`. `tb.other.q` is `1`.
- `#10`: `data` is `b1x0z0110`: hex `x6` (`1x0z` holds `x`, `0110` is 6),
  state `x`. `bus` is `b01z1`: hex `x` (one group, `z` among known bits),
  state `x`. `tb.dut.q` is `1`.
- `#20`: `data` is `b11111111` (hex `ff`), `bus` `b0000` (hex `0`),
  `tb.dut.q` `0`.
- A bit or part select of `data` at `#0`, index 7 the most significant:
  `[3:0]` is `0101` (hex `5`), `[7]` is `1`, `[0:3]` is `1010` (index 0
  first: hex `a`).
