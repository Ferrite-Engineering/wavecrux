# Fixtures: `wavecrux unknowns`

Two dumps of one small design, `no_reset_loop.v`, for the `unknowns`
command and tool (`test/headless/unknowns_command_test.dart`).

## Where they came from

- **Written by:** Icarus Verilog 13.0 (stable), on 2026-11-29, from
  `no_reset_loop.v` in this directory. Run here:

      iverilog -g2005 -o no_reset_loop.vvp no_reset_loop.v
      vvp -n no_reset_loop.vvp

  writes `no_reset_loop.vcd`, and

      iverilog -g2005 -DDUMP_FROM=20 '-DVCD_PATH="no_reset_loop_late.vcd"' -o late.vvp no_reset_loop.v
      vvp -n late.vvp

  writes `no_reset_loop_late.vcd`. (The files were written with an absolute
  `VCD_PATH` to this directory; the contents are the same.) Delete the
  `.vvp` files afterwards.
- **License:** Apache-2.0, as the rest of this repository.

## The design

`core` has a 4-bit counter `count` with an asynchronous reset, a flop
`parity` with no reset that feeds itself (`parity <= parity ^ count[0]`, so
it is `x` for ever in a 4-state simulator), a bus `mixed` whose low two bits
reset and whose high two bits feed themselves (partly `x` for ever), and an
output `never` that nothing assigns. The testbench `tb` holds `rst_n` low
until tick 12, leaves `floating` undriven (`z`), and has a `real` and the
`WIDTH` parameter, which are never unknown.

## What the tests take from them, and from where

Every expectation is read from the dumps' own lines, not from the command's
output:

- `no_reset_loop.vcd`: Icarus gives one identifier to a port and the net it
  is connected to, so `tb.parity` and `tb.u_core.parity` are one signal
  (`"`), as are `tb.floating` and `tb.u_core.spare_in` (`!`) and the two
  `clk` and `rst_n`. `$dumpvars` at `#0` records `x` for `parity` and both
  `never`, `z` for `floating`, `xx00` for both `mixed`. `rst_n` rises at
  `#12`; both `mixed` change to `xx01` at `#25`. At tick 30 the unknown
  signals are therefore `tb.floating` (`z` since 0), `tb.mixed` (`xx01`
  since 25), `tb.never` (`xxxxxxxx` since 0), `tb.parity` (`x` since 0),
  `tb.u_core.mixed` and `tb.u_core.never`, and the two names that share an
  identifier with a listed one, `tb.u_core.parity` (`x` since 0) and
  `tb.u_core.spare_in` (`z` since 0): eight names, six signals.
- `alias.vcd`: written by hand, verbatim from the report that asked for
  aliases to be listed. `!` is declared as `top.a` and `top.u.b`, and `x!` at
  `#0` makes both unknown since tick 0: two names at tick 0.
- `no_reset_loop_late.vcd`: `$dumpvars` runs at `#20`, so before tick 20
  nothing is recorded for any signal but the parameter, whose value Icarus
  writes in a `$dumpall` before the first time stamp.
