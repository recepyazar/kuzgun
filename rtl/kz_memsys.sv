// ============================================================================
// Memory subsystem below the L1s:
//   I$ 0 ---\
//   D$ 0 ----\
//   ...       >-- arbiter --> [L2 (can be bypassed at run time)] --> DRAM model
//   I$ N-1 --/
//   D$ N-1 -/
// The arbiter serves the 2 * NUM_HARTS L1s in round-robin order and puts the
// hart number into the upper request-id bits; read responses are routed back
// by request id (hart, MID_IC / MID_DC) with the hart bits cleared again.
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
  input  line_req_t   ic_req [NUM_HARTS],
  output line_rsp_t   ic_rsp [NUM_HARTS],
  input  line_req_t   dc_req [NUM_HARTS],
  output line_rsp_t   dc_rsp [NUM_HARTS],
  // COH: the D$s talk to the coherent L2 on channels A..E
  input  coh_a_t      dc_a [NUM_HARTS],
  output logic        dc_a_rdy [NUM_HARTS],
  output coh_b_t      dc_b [NUM_HARTS],
  input  logic        dc_b_rdy [NUM_HARTS],
  input  coh_c_t      dc_c [NUM_HARTS],
  output logic        dc_c_rdy [NUM_HARTS],
  output coh_d_t      dc_d [NUM_HARTS],
  input  logic        dc_d_rdy [NUM_HARTS],
  input  coh_e_t      dc_e [NUM_HARTS],
  output logic        dc_e_rdy [NUM_HARTS]
);
  line_req_t dr_req;
  line_rsp_t dr_rsp;
  if (COH) begin : g_coh
    // coherent L2 (kz_l2c); each I$ reads with Get through a small adapter
    coh_a_t ica [NUM_HARTS]; logic ica_rdy [NUM_HARTS];
    coh_d_t icd [NUM_HARTS]; logic icd_rdy [NUM_HARTS];
    for (genvar h = 0; h < NUM_HARTS; h++) begin : g_ic
      assign ica[h] = '{valid: ic_req[h].valid, op: A_GET, line: ic_req[h].addr[55:6], source: ic_req[h].id};
      assign ic_rsp[h] = '{gnt: ica_rdy[h], rvalid: icd[h].valid, rid: icd[h].source, rdata: icd[h].data};
      assign icd_rdy[h] = 1'b1;
      assign dc_rsp[h] = '0;
    end
    kz_l2c #(.N(NUM_HARTS), .SETS(L2_SETS), .WAYS(L2_WAYS)) u_l2c (
      .clk, .rst_n,
      .dc_a, .dc_a_rdy, .dc_b, .dc_b_rdy, .dc_c, .dc_c_rdy, .dc_d, .dc_d_rdy, .dc_e, .dc_e_rdy,
      .ic_a(ica), .ic_a_rdy(ica_rdy), .ic_d(icd), .ic_d_rdy(icd_rdy),
      .dn_req(dr_req), .dn_rsp(dr_rsp)
    );
  end else begin : g_line
    for (genvar h = 0; h < NUM_HARTS; h++) begin : g_tie
      assign dc_a_rdy[h] = 1'b0; assign dc_b[h] = '0; assign dc_c_rdy[h] = 1'b0;
      assign dc_d[h] = '0; assign dc_e_rdy[h] = 1'b0;
    end
  // ---------------------------------------------------------------- L1 arbiter
  // sources: 2h = I$ of hart h, 2h + 1 = D$ of hart h; rr is the source
  // favoured next (the one after the last granted)
  localparam int NS  = 2 * NUM_HARTS;
  localparam int SW  = $clog2(NS);
  line_req_t src_req [NS];
  line_req_t up_req;
  line_rsp_t up_rsp;
  logic [SW-1:0] rr, pick;

  for (genvar h = 0; h < NUM_HARTS; h++) begin : g_src
    assign src_req[2*h]     = ic_req[h];
    assign src_req[2*h + 1] = dc_req[h];
  end

  always_comb begin
    pick = rr;
    for (int k = NS - 1; k >= 0; k--) begin
      int i;
      i = (int'(rr) + k) % NS;
      if (src_req[i].valid) pick = SW'(i);
    end
    up_req = src_req[pick];
    if (HART_W > 0) up_req.id = up_req.id | (MID_W'(int'(pick) / 2) << 6);
  end

  for (genvar h = 0; h < NUM_HARTS; h++) begin : g_rsp
    logic mine;
    assign mine = (HART_W == 0) || (int'(up_rsp.rid) >> 6) == h;
    always_comb begin
      line_rsp_t r;
      r = up_rsp;
      r.rid = MID_W'(up_rsp.rid[5:0]);             // hart bits cleared
      ic_rsp[h] = r;
      dc_rsp[h] = r;
      ic_rsp[h].gnt    = up_rsp.gnt && int'(pick) == 2*h     && src_req[2*h].valid;
      dc_rsp[h].gnt    = up_rsp.gnt && int'(pick) == 2*h + 1 && src_req[2*h + 1].valid;
      ic_rsp[h].rvalid = up_rsp.rvalid && mine && up_rsp.rid[5:4] == MID_IC[5:4];
      dc_rsp[h].rvalid = up_rsp.rvalid && mine && up_rsp.rid[5:4] == MID_DC[5:4];
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) rr <= '0;
    else if (up_rsp.gnt && up_req.valid) rr <= SW'((int'(pick) + 1) % NS);
  end

  // ---------------------------------------------------------------- L2 / bypass
  line_req_t l2_up_req, l2_dn_req;
  line_rsp_t l2_up_rsp, l2_dn_rsp;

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

  end   // g_line

  kz_dram u_dram (
    .clk, .rst_n, .lat(mem_lat), .ii(mem_ii),
    .jitter(mem_jitter), .stall(mem_stall), .seed(stress_seed),
    .req(dr_req), .rsp(dr_rsp)
  );
endmodule
