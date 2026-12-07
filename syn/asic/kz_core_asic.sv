// ASIC top for the physical flows (OpenLane): kz_core without the
// simulation-only outputs (store trace for co-simulation, performance
// counters, WFI fast-forward hint), so they are not routed to pins and their
// logic is removed.  The run-time chicken bits stay pins.
module kz_core_asic
  import kz_pkg::*;
(
  input  logic        clk,
  input  logic        rst_n,
  input  mem_cfg_t    mem_cfg,
  output line_req_t   ic_req,
  input  line_rsp_t   ic_rsp,
  output line_req_t   dc_req,
  input  line_rsp_t   dc_rsp,
  output io_req_t     io_req,
  input  io_rsp_t     io_rsp,
  input  logic        mtip,
  input  logic        msip,
  input  logic        meip,
  input  logic        seip,
  input  logic [63:0] mtime
);
  kz_core u_core (
    .clk, .rst_n, .mem_cfg, .ic_req, .ic_rsp, .dc_req, .dc_rsp, .io_req, .io_rsp,
    .mtip, .msip, .meip, .seip, .mtime, .hartid('0),
    .dc_a(), .dc_a_rdy(1'b0), .dc_b('0), .dc_b_rdy(), .dc_c(), .dc_c_rdy(1'b0), .dc_d('0), .dc_d_rdy(),
    .dc_e(), .dc_e_rdy(1'b0),
    .dbg_st_valid(), .dbg_st_addr(), .dbg_st_data(), .dbg_st_mask(), .wfi_wait(), .perf()
  );
endmodule
