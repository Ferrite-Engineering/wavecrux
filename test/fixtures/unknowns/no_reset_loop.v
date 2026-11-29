// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The fixture of `wavecrux unknowns`: a flop with no reset on a feedback
// loop, which a 4-state simulator keeps at x for ever, beside flops that
// reset. `no_reset_loop.vcd` is this file simulated by Icarus Verilog; the
// command that wrote it is in PROVENANCE.md beside it.

`timescale 1ns / 1ns

module core #(
    parameter WIDTH = 4
) (
    input  wire             clk,
    input  wire             rst_n,
    input  wire             spare_in,
    output reg  [WIDTH-1:0] count,
    output reg              parity,
    output reg  [WIDTH-1:0] mixed,
    output reg  [      7:0] never
);
  // `never` is assigned nowhere, and `spare_in` is driven by nothing.
  // Resets: known from the first reset onwards.
  always @(posedge clk or negedge rst_n)
    if (!rst_n) count <= {WIDTH{1'b0}};
    else count <= count + 1'b1;

  // No reset, and it feeds itself: x ^ anything is x, so it never leaves x.
  always @(posedge clk) parity <= parity ^ count[0];

  // Half a bus: the low half resets, the high half feeds itself, so the bus
  // is partly x for ever.
  always @(posedge clk or negedge rst_n)
    if (!rst_n) mixed[1:0] <= 2'b00;
    else mixed[1:0] <= count[1:0];
  always @(posedge clk) mixed[3:2] <= mixed[3:2] + 2'b01;
endmodule

module tb;
  reg        clk = 1'b0;
  reg        rst_n = 1'b0;
  wire [3:0] count;
  wire       parity;
  wire [3:0] mixed;
  // Nothing drives it: z.
  wire       floating;
  // Nothing assigns it: x.
  wire [7:0] never;
  real       ratio = 0.5;

  core u_core (
      .clk(clk),
      .rst_n(rst_n),
      .spare_in(floating),
      .count(count),
      .parity(parity),
      .mixed(mixed),
      .never(never)
  );

  always #5 clk = ~clk;

  initial begin
    #12 rst_n = 1'b1;
    #48 $finish;
  end

  // DUMP_FROM starts the dump late, as a testbench that skips reset does:
  // before it, nothing is recorded for any signal.
  initial begin
`ifdef VCD_PATH
    $dumpfile(`VCD_PATH);
`else
    $dumpfile("no_reset_loop.vcd");
`endif
`ifdef DUMP_FROM
    #(`DUMP_FROM);
`endif
    $dumpvars(0, tb);
  end
endmodule
