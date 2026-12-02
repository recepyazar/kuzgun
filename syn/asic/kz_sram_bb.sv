// Black-box SRAM wrappers for ASIC flows: every kz_sram_* instance stays a
// hierarchical cell (DEPTH / WIDTH visible in its name) to be mapped onto
// SRAM macros; nothing inside is synthesised into flops.

(* blackbox *)
module kz_sram_sp #(
  parameter int DEPTH  = 64,
  parameter int WIDTH  = 64,
  parameter int NSLICE = 1
) (
  input  logic                     clk,
  input  logic                     en,
  input  logic                     we,
  input  logic [$clog2(DEPTH)-1:0] addr,
  input  logic [WIDTH-1:0]         wdata,
  input  logic [NSLICE-1:0]        wmask,
  output logic [WIDTH-1:0]         rdata
);
endmodule

(* blackbox *)
module kz_sram_dp #(
  parameter int DEPTH  = 64,
  parameter int WIDTH  = 64,
  parameter int NSLICE = 1
) (
  input  logic                     clk,
  input  logic                     re,
  input  logic [$clog2(DEPTH)-1:0] raddr,
  output logic [WIDTH-1:0]         rdata,
  input  logic                     we,
  input  logic [$clog2(DEPTH)-1:0] waddr,
  input  logic [WIDTH-1:0]         wdata,
  input  logic [NSLICE-1:0]        wmask
);
endmodule

(* blackbox *)
module kz_sram_2r1w #(
  parameter int DEPTH  = 64,
  parameter int WIDTH  = 64
) (
  input  logic                     clk,
  input  logic                     rea,
  input  logic [$clog2(DEPTH)-1:0] raddra,
  output logic [WIDTH-1:0]         rdataa,
  input  logic                     reb,
  input  logic [$clog2(DEPTH)-1:0] raddrb,
  output logic [WIDTH-1:0]         rdatab,
  input  logic                     we,
  input  logic [$clog2(DEPTH)-1:0] waddr,
  input  logic [WIDTH-1:0]         wdata
);
endmodule
