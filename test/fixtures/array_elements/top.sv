// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0
//
// Unpacked arrays for the array-element naming tests: a 2-element array of
// 2-bit words (the shape of the camera-interface case in wavecrux#139) and a
// 2x3 array of bytes. See PROVENANCE.md for how the dumps were written.
module top (input logic clk);
  logic [1:0] cam_dphy_dat [2];
  logic [7:0] m [2][3];
  initial begin
    cam_dphy_dat[0] = 2'b01;
    cam_dphy_dat[1] = 2'b10;
    for (int i = 0; i < 2; i++)
      for (int j = 0; j < 3; j++)
        m[i][j] = 8'(i * 16 + j);
  end
  always_ff @(posedge clk) begin
    cam_dphy_dat[0] <= cam_dphy_dat[0] + 2'd1;
    cam_dphy_dat[1] <= cam_dphy_dat[1] - 2'd1;
  end
endmodule
