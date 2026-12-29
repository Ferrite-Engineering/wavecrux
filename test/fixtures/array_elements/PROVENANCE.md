# Fixtures: array element names

Dumps whose array elements must keep the name the dump gives them, for
`test/headless/array_element_names_cli_test.dart`,
`test/services/remote/wcp_array_elements_test.dart` and the hierarchy rewrite
in `lib/services/waveform/array_element_names.dart`.

## Where they came from

- **`esc.vcd`**: the file in the open-core issue about escaped names
  (wavecrux#132), verbatim: Icarus Verilog's spelling of an unpacked array
  word, `$var reg 8 ! \mem[0] $end`, beside `memory` and `clk` in `top`.
- **`array_scope.vcd`**: written by hand in the shape the issue about
  Verilator arrays (wavecrux#139) reports from a camera-interface design: a scope
  `cam_dphy_dat` holding one 2-bit variable per element, named
  `cam_dphy_dat[0]` and `cam_dphy_dat[1]`.
- **`verilator_unpacked_array.vcd`** and **`verilator_unpacked_array.fst`**:
  written by Verilator 5.052 from `top.sv` and `tb.cpp` in this directory, on
  macOS arm64:

      verilator --cc --exe --build --trace-fst -Wno-fatal \
        -CFLAGS -I/opt/homebrew/include -LDFLAGS -L/opt/homebrew/lib \
        --Mdir obj_fst -o Vtop top.sv tb.cpp
      obj_fst/Vtop verilator_unpacked_array.fst
      verilator --cc --exe --build --trace-vcd -Wno-fatal \
        --Mdir obj_vcd -o Vtop top.sv tb.cpp
      obj_vcd/Vtop verilator_unpacked_array.vcd

  Delete the `obj_*` directories afterwards.
- **`legacy_2_0.wavecrux`**: a session in the 2.0 document format
  (version 4) for `array_scope.vcd`, written by hand with the paths 2.0 saved
  for its elements (`top.cam_dphy_dat.cam_dphy_dat.[0]`) on a signal row, a
  decoder binding, a Stage binding and an annotation.
- **License:** Apache-2.0, as the rest of this repository.

## What the tests take from them, and from where

Every expected name and value is read from the dump text, or from GTKWave's
display of it, never from WaveCrux's output:

- `esc.vcd`: the word is `top.\mem[0]` (the `$var` line); its value at 0 is
  `00000000` (`b00000000 !` at `#0`).
- `array_scope.vcd`: the elements are `top.cam_dphy_dat.cam_dphy_dat[0]` and
  `[1]` (scope plus variable name, as GTKWave shows them);
  `cam_dphy_dat[0]` is `10` at 10 (`b10 !` at `#10`).
- `verilator_unpacked_array.vcd`: Verilator names each element in full with
  its bit range, `cam_dphy_dat[0] [1:0]` and `m[1][2] [7:0]`, directly in
  `top`, so the paths are `TOP.top.cam_dphy_dat[0]` and `TOP.top.m[1][2]`;
  `m[1][2]` is `00010010` at 0 (`b00010010 '`), `cam_dphy_dat[0]` is `10` at
  5 (`b10 )` after `#5`).
- `verilator_unpacked_array.fst`: `fst2vcd` prints a scope per array
  dimension (`cam_dphy_dat`; `m`, then `[0]` and `[1]`) holding each element
  under its full name, so the paths are
  `TOP.top.cam_dphy_dat.cam_dphy_dat[0]` and `TOP.top.m.[1].m[1][2]`;
  `cam_dphy_dat[0]` is `10` at 5 and `m[1][2]` is `00010010` at 0. wellen
  0.25.7 loses the names of `m[0][0]` and `m[1][1]` in this file (an element
  whose last index equals its parent scope's; upstream ekiwi/wellen#153), so
  the tests check only that those two are not given a wrong name.
