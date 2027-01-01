# Fixture: CXP signal values

`values.vcd`, `bit_declared.vcd`, `declared_ranges.vcd` and
`reopened_scope.vcd`, for WaveCrux's answer to a CXP
`request_signal_values`
(`test/services/remote/cxp/cxp_signal_values_test.dart`) and for the
command line's refusal of a path more than one signal holds
(`test/headless/ambiguous_signal_path_test.dart`), which the assistant, WCP,
a CXP inbound highlight and a `wavecrux://` link refuse the same way
(`test/services/ambiguous_signal_path_surfaces_test.dart`).

## Where it came from

- **Written by:** hand, `values.vcd` and `bit_declared.vcd` on 2026-12-30
  and `declared_ranges.vcd` with its `declared_ranges.expected.json` and
  `reopened_scope.vcd` on 2026-12-31, for these tests. No simulator wrote
  them; every line is in the files as shown.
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
- A bit or part select of `data`, declared `[7:0]`, is read against that
  range, index `i` first (CXP §9.13.2). At `#0` the first character of
  `10100101` is bit 7: `[3:0]` is `0101` (hex `5`), `[7]` is `1`, `[0:3]`
  read bit 0 first is `1010` (hex `a`), and `[8]` is outside the range:
  `unknown_path`.

## `bit_declared.vcd`

`tb.dut` holds an 8-bit `data` and four 1-bit wires declared bit by bit,
as a gate-level netlist's dump declares each bit of a register:

- `$var wire 1 " q [3] $end` and `$var wire 1 # q [1] $end`. The reader
  (wellen) takes the index off the name, so both are named `q`, with
  declared ranges `[3]` and `[1]`; their indices are not adjacent, so
  wellen keeps them as two variables and the full path `tb.dut.q` belongs
  to both. At `#0` bit 3 is `1` and bit 1 is `0`, at `#10` the reverse. A
  request for `top.q` names two wires and states no value
  (`unavailable`). `top.q[3]` (no trace signal has that name, so the select
  is taken off and `tb.dut.q` is what remains) is read from the one wire
  declared `[3]`: `1` at `#0`, `0` at `#10`; `top.q[1]` the reverse. No
  wire is declared `[2]`, so `top.q[2]` and `top.q[3:1]` are
  `unknown_path`. On the command line `--signal tb.dut.q` is refused as
  ambiguous, and each wire's signal reference reads it, as does its path
  and declared index: `tb.dut.q[3]` reads `1` at `#0` and `0` at `#10`,
  `tb.dut.q[1]` the reverse, and every answer names each wire so.
- `$var wire 1 $ r [3] $end` and `$var wire 1 % r [2] $end`, declared one
  after the other with adjacent indices, which wellen joins into one 2-bit
  variable `r` declared `[3:2]`. At `#0` it is `10` (hex `2`): `r[3]` is
  `1`, `r[2]` is `0`; at `#10` `01` (hex `1`): `r[3]` is `0`, `r[2]` is
  `1`. `r[1]` is outside `[3:2]`: `unknown_path`.

`data` is `b10100101` throughout: hex `a5`.

## `declared_ranges.vcd`

`tb.dut` holds `hi`, declared `[15:8]`; `asc`, declared ascending `[0:7]`;
and a 4-bit `plain` declared with no range, which is read as `[3:0]`. A
value's first character is the left index of the declaration (bit 15 of
`hi`, bit 0 of `asc`). `declared_ranges.expected.json` writes out, by hand
from these lines, each variable's range and the value of every select its
requests name, so the FFI reader and the WebAssembly reader
(`integration_test/web/web_declared_ranges_test.dart`) are held to one gold:

- `#0`: `hi` is `b11000101` (hex `c5`): `[15]` `1`, `[9]` `0`, `[8]` `1`,
  `[15:12]` `1100` (hex `c`), `[12:8]` `00101` (hex `05`); `[7]`, `[3]`,
  `[16]` and `[11:4]` are outside `[15:8]`: `unknown_path`. `asc` is
  `b10000010` (hex `82`): `[0]` `1`, `[6]` `1`, `[7]` `0`, `[0:3]` `1000`
  (hex `8`), `[4:7]` `0010` (hex `2`), `[7:4]` read bit 7 first `0100` (hex
  `4`); `[8]` is `unknown_path`. `plain` is `b0110` (hex `6`): `[0]` `0`,
  `[1]` `1`, `[3:1]` `011` (hex `3`); `[4]` is `unknown_path`.
- `#10`: `hi` is `b0101x011` (hex `5x`, state `x`): `[11]` `x`, `[10:8]`
  `011` (hex `3`), `[11:8]` `x011` (hex `x`, state `x`). `asc` is
  `b01z00001`: `[2]` `z`, `[0:3]` `01z0` (hex `x`, state `x`), `[7]` `1`.
  `plain` is `b1001`: `[3]` `1`, `[0]` `1`, `[2:1]` `00` (hex `0`).

## `reopened_scope.vcd`

The scope `tb` is opened twice, and each opening declares the same two
wires with the same identifier codes: a 1-bit `a` (code `!`) and a 4-bit
`v [3:0]` (code `"`), as a dump whose `$dumpvars` calls overlap writes
them. The reader (wellen) merges the two openings into one `tb` holding two
variables for each wire, with one signal reference between them. They are
one wire, so `tb.a` and `tb.v` each name it and are read, never refused as
ambiguous:

- `#0`: `a` is `1`; `v` is `b1010` (hex `a`): `[3]` `1`, `[0]` `0`,
  `[2:1]` `01` (hex `1`); `[4]` is outside `[3:0]`: `unknown_path`.
- `#10`: `a` is `0`; `v` is `b0110` (hex `6`). The last time stamp is
  `#20`, where nothing changes.
