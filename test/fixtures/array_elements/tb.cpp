// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0
//
// Verilator harness for top.sv: toggles clk every 5 ps to tick 40 and writes
// an FST (--trace-fst) or a VCD (--trace-vcd) to the path in argv[1].

#include "Vtop.h"
#include "verilated.h"
#if VM_TRACE_FST
#include "verilated_fst_c.h"
using Trace = VerilatedFstC;
#else
#include "verilated_vcd_c.h"
using Trace = VerilatedVcdC;
#endif

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  Verilated::traceEverOn(true);
  Vtop *top = new Vtop;
  Trace *tfp = new Trace;
  top->trace(tfp, 99);
  tfp->open(argc > 1 ? argv[1] : "out.trace");
  top->clk = 0;
  for (int t = 0; t <= 40; t += 5) {
    top->eval();
    tfp->dump(t);
    top->clk = !top->clk;
  }
  tfp->close();
  delete top;
  return 0;
}
