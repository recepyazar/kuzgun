// ============================================================================
// Synthesis versions of the generic SRAM wrappers (same interface and
// behaviour as rtl/kz_sram.sv).  The simulation models write a masked word
// as a whole-word read-modify-write (a Verilator workaround), which adds an
// asynchronous read port and keeps synthesis tools from inferring block RAM;
// here every slice is written separately, the usual byte-enable template.
// ============================================================================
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
  localparam int SW = WIDTH / NSLICE;
  logic [WIDTH-1:0] mem [DEPTH];
  always_ff @(posedge clk) begin
    if (en) begin
      if (we) begin
        for (int s = 0; s < NSLICE; s++)
          if (wmask[s]) mem[addr][s*SW +: SW] <= wdata[s*SW +: SW];
      end else begin
        rdata <= mem[addr];
      end
    end
  end
endmodule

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
  localparam int SW = WIDTH / NSLICE;
  logic [WIDTH-1:0] mem [DEPTH];
  always_ff @(posedge clk) begin
    if (re) rdata <= mem[raddr];
    if (we)
      for (int s = 0; s < NSLICE; s++)
        if (wmask[s]) mem[waddr][s*SW +: SW] <= wdata[s*SW +: SW];
  end
endmodule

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
  kz_sram_dp #(.DEPTH(DEPTH), .WIDTH(WIDTH)) u_a (
    .clk, .re(rea), .raddr(raddra), .rdata(rdataa), .we, .waddr, .wdata, .wmask(1'b1)
  );
  kz_sram_dp #(.DEPTH(DEPTH), .WIDTH(WIDTH)) u_b (
    .clk, .re(reb), .raddr(raddrb), .rdata(rdatab), .we, .waddr, .wdata, .wmask(1'b1)
  );
endmodule
