// ============================================================================
// Memory subsystem below the L1s:
//   I$ ---\
//          >-- arbiter --> [L2 (can be bypassed at run time)] --> DRAM model
//   D$ ---/
// Read responses are routed back to the L1s by request id (MID_IC / MID_DC).
// ============================================================================
module kz_memsys
  import kz_pkg::*;
(
  input  logic        clk,
  input  logic        rst_n,
  input  mem_cfg_t    cfg,
  input  logic [15:0] mem_lat,
  input  logic [7:0]  mem_ii,
  input  logic [7:0]  mem_jitter,     // DRAM stress knobs (see kz_dram)
  input  logic [6:0]  mem_stall,
  input  logic [31:0] stress_seed,
  input  line_req_t   ic_req,
  output line_rsp_t   ic_rsp,
  input  line_req_t   dc_req,
  output line_rsp_t   dc_rsp
);
  // ---------------------------------------------------------------- L1 arbiter
  line_req_t up_req;
  line_rsp_t up_rsp;
  logic      rr, pick_d;

  assign pick_d = dc_req.valid && (!ic_req.valid || rr);
  assign up_req = pick_d ? dc_req : ic_req;

  always_comb begin
    ic_rsp = up_rsp;
    dc_rsp = up_rsp;
    ic_rsp.gnt    = up_rsp.gnt && !pick_d && ic_req.valid;
    dc_rsp.gnt    = up_rsp.gnt &&  pick_d;
    ic_rsp.rvalid = up_rsp.rvalid && (up_rsp.rid[MID_W-1:4] == MID_IC[MID_W-1:4]);
    dc_rsp.rvalid = up_rsp.rvalid && (up_rsp.rid[MID_W-1:4] == MID_DC[MID_W-1:4]);
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) rr <= 1'b0;
    else if (up_rsp.gnt && up_req.valid) rr <= !pick_d;
  end

  // ---------------------------------------------------------------- L2 / bypass
  line_req_t l2_up_req, l2_dn_req, dr_req;
  line_rsp_t l2_up_rsp, l2_dn_rsp, dr_rsp;

  logic l2_off;                        // bypassed at run time or not built (HAS_L2 = 0)
  assign l2_off = cfg.l2_off || !HAS_L2;
  always_comb begin
    l2_up_req = up_req;
    l2_up_req.valid = up_req.valid && !l2_off;
    dr_req = l2_off ? up_req : l2_dn_req;
    up_rsp    = l2_off ? dr_rsp : l2_up_rsp;
    l2_dn_rsp = dr_rsp;
    if (l2_off) l2_dn_rsp = '0;
  end

  if (HAS_L2) begin : g_l2
    kz_l2 u_l2 (
      .clk, .rst_n,
      .up_req(l2_up_req), .up_rsp(l2_up_rsp),
      .dn_req(l2_dn_req), .dn_rsp(l2_dn_rsp)
    );
  end else begin : g_no_l2
    assign l2_up_rsp = '0; assign l2_dn_req = '0;
  end

  kz_dram u_dram (
    .clk, .rst_n, .lat(mem_lat), .ii(mem_ii),
    .jitter(mem_jitter), .stall(mem_stall), .seed(stress_seed),
    .req(dr_req), .rsp(dr_rsp)
  );
endmodule
