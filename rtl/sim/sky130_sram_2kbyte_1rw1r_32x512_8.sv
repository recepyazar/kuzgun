// Simulation model of the sky130 OpenRAM macro sky130_sram_2kbyte_1rw1r_32x512_8
// (same module name and ports as the PDK's, for Verilator; the physical
// flow uses the macro itself).  The macro registers its inputs at the rising
// edge and has the read data before the next one (one cycle of latency, like
// kz_sram_sp); its output is valid only in that cycle (X afterwards): this
// model drives X-like garbage (all ones) in the other cycles, so a design
// that reads dout one cycle late fails in simulation too.  Port 1 (read
// only) is modelled the same way.
module sky130_sram_2kbyte_1rw1r_32x512_8 (
`ifdef USE_POWER_PINS
  inout         vccd1,
  inout         vssd1,
`endif
  input         clk0,
  input         csb0,
  input         web0,
  input  [3:0]  wmask0,
  input  [8:0]  addr0,
  input  [31:0] din0,
  output [31:0] dout0,
  input         clk1,
  input         csb1,
  input  [8:0]  addr1,
  output [31:0] dout1
);
  logic [31:0] mem [512];
  logic [31:0] q0, q1;
  logic        v0, v1;
  logic [31:0] m0;
  always_comb for (int b = 0; b < 4; b++) m0[8*b +: 8] = {8{wmask0[b]}};
  always_ff @(posedge clk0) begin
    v0 <= !csb0 && web0;
    if (!csb0 && web0) q0 <= mem[addr0];
    // (whole-word read-modify-write: Verilator 5.028 mis-schedules masked
    // writes into array elements inside loops)
    if (!csb0 && !web0) mem[addr0] <= (mem[addr0] & ~m0) | (din0 & m0);
  end
  always_ff @(posedge clk1) begin
    v1 <= !csb1;
    if (!csb1) q1 <= mem[addr1];
  end
  assign dout0 = v0 ? q0 : '1;
  assign dout1 = v1 ? q1 : '1;
endmodule
