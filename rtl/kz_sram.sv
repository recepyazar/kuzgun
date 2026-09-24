// ============================================================================
// Generic SRAM wrappers.  Every cache and predictor array in Kuzgun goes
// through these two modules, so retargeting to FPGA block RAM or to ASIC
// macros (OpenRAM, sram22, a foundry compiler) only means replacing them.
//
// kz_sram_sp : single port (1RW).  One access per cycle: a read (en & !we)
//              returns mem[addr] in rdata during the NEXT cycle; a write
//              (en & we) updates the slices selected by wmask.  rdata holds
//              its value on cycles without a read (it is not valid after a
//              write; callers never rely on it).
// kz_sram_dp : one read port + one write port (1R1W).  A read of the address
//              written in the same cycle returns the OLD data (read-first);
//              callers that care bypass the write themselves.
// kz_sram_2r1w : two read ports + one write port, built from two 1R1W
//              copies that share the write (the usual way to get a second
//              read port); twice the storage of kz_sram_dp.
//
// wmask has NSLICE bits, each covering WIDTH/NSLICE bits.  Contents are not
// reset (like a real SRAM); state that needs a reset or a flash clear
// (valid bits, replacement state) is kept in flops next to the arrays.
// Note: masked writes are modelled as a whole-word read-modify-write because
// the Verilator scheduler mishandles non-blocking writes to variable part-selects of
// array elements inside loops.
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
        logic [WIDTH-1:0] m;
        for (int s = 0; s < NSLICE; s++) m[s*SW +: SW] = {SW{wmask[s]}};
        mem[addr] <= (mem[addr] & ~m) | (wdata & m);     // whole-word write (see note)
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
    if (we) begin
      logic [WIDTH-1:0] m;
      for (int s = 0; s < NSLICE; s++) m[s*SW +: SW] = {SW{wmask[s]}};
      mem[waddr] <= (mem[waddr] & ~m) | (wdata & m);
    end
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
