// ============================================================================
// Kuzgun core top
// ============================================================================
module kz_core
  import kz_pkg::*;
(
  input  logic         clk,
  input  logic         rst_n,
  // I-cache memory port
  output logic         ic_req,
  output logic [55:0]  ic_addr,
  input  logic         ic_gnt,
  input  logic         ic_rvalid,
  input  logic [511:0] ic_rdata,
  // D-cache memory port
  output logic         dc_req,
  output logic         dc_we,
  output logic [55:0]  dc_addr,
  output logic [511:0] dc_wdata,
  input  logic         dc_gnt,
  input  logic         dc_rvalid,
  input  logic [511:0] dc_rdata,
  // IO port
  output logic         io_req,
  output logic         io_we,
  output logic [55:0]  io_addr,
  output logic [63:0]  io_wdata,
  output logic [7:0]   io_mask,
  input  logic         io_gnt,
  input  logic         io_rvalid,
  input  logic [63:0]  io_rdata,
  // interrupts
  input  logic         mtip,
  input  logic         msip,
  input  logic         meip,
  input  logic         seip,
  input  logic [63:0]  mtime,
  // debug
  output logic         dbg_st_valid,
  output logic [55:0]  dbg_st_addr,
  output logic [63:0]  dbg_st_data,
  output logic [1:0]   dbg_commit,
  output logic [63:0]  perf_cycles,
  output logic [63:0]  perf_instret,
  output logic [63:0]  perf_cond_br,
  output logic [63:0]  perf_cond_misp,
  output logic [63:0]  perf_jalr,
  output logic [63:0]  perf_jalr_misp,
  output logic [63:0]  perf_dec_redirect
);
  // ======================================================================
  // CSR state
  // ======================================================================
  logic [1:0]  priv;
  logic        sv39, mprv, sum, mxr, fs_off, tvm, tw, tsr;
  logic [1:0]  mpp;
  logic [43:0] satp_ppn;
  logic [2:0]  frm;
  logic        irq_take;
  logic [5:0]  irq_code;

  // ======================================================================
  // global control
  // ======================================================================
  logic        flush;              // backend flush (from commit)
  logic        fe_redirect;        // frontend redirect from commit
  logic [63:0] fe_redirect_pc;
  logic        bk_redirect;
  logic [63:0] bk_redirect_pc;
  logic        dec_redirect;
  logic [63:0] dec_redirect_pc;
  logic        tlb_flush, ic_flush;

  // ======================================================================
  // Frontend
  // ======================================================================
  logic        ptw_i_req;  logic [26:0] ptw_i_vpn;
  logic        ptw_d_req;  logic [26:0] ptw_d_vpn;
  logic        ptw_rsp_valid, ptw_rsp_is_d, ptw_rsp_pf, ptw_rsp_af;
  logic [26:0] ptw_rsp_vpn;  logic [43:0] ptw_rsp_ppn; logic [1:0] ptw_rsp_level; logic [7:0] ptw_rsp_perm;

  logic        btb_upd, btb_upd_cond, btb_upd_taken;
  logic [63:0] btb_upd_pc, btb_upd_target;
  logic        d_btb_upd, d_btb_upd_cond, d_btb_upd_taken;
  logic [63:0] d_btb_upd_pc, d_btb_upd_target;
  logic        x_btb_upd;
  logic [63:0] x_btb_upd_pc, x_btb_upd_target;

  logic [1:0]  fq_valid, fq_deq;
  logic [63:0] fq_pc [2];
  logic [31:0] fq_raw [2];
  logic        fq_btb_taken [2];
  logic [63:0] fq_btb_target [2];
  logic        fq_exc [2];
  logic [5:0]  fq_cause [2];
  logic [63:0] fq_tval [2];

  logic        f_redirect;
  logic [63:0] f_redirect_pc;
  always_comb begin
    f_redirect = fe_redirect || bk_redirect || dec_redirect;
    f_redirect_pc = fe_redirect ? fe_redirect_pc : (bk_redirect ? bk_redirect_pc : dec_redirect_pc);
  end

  assign btb_upd        = x_btb_upd || d_btb_upd;
  assign btb_upd_pc     = x_btb_upd ? x_btb_upd_pc : d_btb_upd_pc;
  assign btb_upd_target = x_btb_upd ? x_btb_upd_target : d_btb_upd_target;
  assign btb_upd_cond   = x_btb_upd ? 1'b0 : d_btb_upd_cond;
  assign btb_upd_taken  = x_btb_upd ? 1'b1 : d_btb_upd_taken;

  kz_frontend u_fe (
    .clk, .rst_n,
    .redirect(f_redirect), .redirect_pc(f_redirect_pc),
    .ic_flush(ic_flush), .tlb_flush(tlb_flush),
    .priv(priv), .sv39(sv39),
    .ptw_req(ptw_i_req), .ptw_vpn(ptw_i_vpn),
    .ptw_rsp_valid, .ptw_rsp_is_d, .ptw_rsp_pf, .ptw_rsp_af, .ptw_rsp_vpn, .ptw_rsp_ppn,
    .ptw_rsp_level, .ptw_rsp_perm,
    .mem_req(ic_req), .mem_addr(ic_addr), .mem_gnt(ic_gnt), .mem_rvalid(ic_rvalid), .mem_rdata(ic_rdata),
    .btb_upd, .btb_upd_pc, .btb_upd_target, .btb_upd_cond, .btb_upd_taken,
    .fq_valid, .fq_pc, .fq_raw, .fq_btb_taken, .fq_btb_target, .fq_exc, .fq_cause, .fq_tval,
    .fq_deq
  );

  // ======================================================================
  // Decode
  // ======================================================================
  logic [1:0]  dr_valid, rn_accept;
  uop_t        dr_uop [2];
  logic        bp_c_valid, bp_c_taken, bp_c_rvc;
  logic [63:0] bp_c_pc;
  cf_e         bp_c_cf;
  logic [2:0]  pred_src;

  kz_decode u_dec (
    .clk, .rst_n,
    .fq_valid, .fq_pc, .fq_raw, .fq_btb_taken, .fq_btb_target, .fq_exc, .fq_cause, .fq_tval,
    .fq_deq,
    .fs_off(fs_off),
    .flush(flush), .bk_redirect(bk_redirect),
    .dec_redirect, .dec_redirect_pc,
    .btb_upd(d_btb_upd), .btb_upd_pc(d_btb_upd_pc), .btb_upd_target(d_btb_upd_target),
    .btb_upd_cond(d_btb_upd_cond), .btb_upd_taken(d_btb_upd_taken),
    .c_valid(bp_c_valid), .c_pc(bp_c_pc), .c_cf(bp_c_cf), .c_taken(bp_c_taken), .c_rvc(bp_c_rvc),
    .dr_valid, .dr_uop, .rn_accept,
    .pred_src
  );

  // ======================================================================
  // Wakeup / writeback buses
  // ======================================================================
  logic [NUM_WAKE-1:0] wk_valid;
  logic [PREG_W-1:0]   wk_tag [NUM_WAKE];
  wb_t                 wbb [NUM_WB];

  // ======================================================================
  // Rename + dispatch
  // ======================================================================
  logic [PREG_W:0]  free_regs;
  uop_t             rn_uop [2];
  logic [2:0]       rn_rdy [2];
  logic [ROB_W-1:0] rob_tail, rob_head;
  logic [ROB_W:0]   rob_free, rob_count;
  logic [$clog2(IQ_INT):0] iqi_free;
  logic [$clog2(IQ_FP):0]  iqf_free;
  logic [MEMQ_W:0]  memq_free;

  logic [1:0]       cm_valid;
  logic             cm_rd_en [2], cm_rd_fp [2];
  logic [4:0]       cm_rd [2];
  logic [PREG_W-1:0] cm_pdst [2], cm_old [2];

  function automatic logic is_int_fu(input fu_e f);
    return (f == FU_ALU) || (f == FU_BRU) || (f == FU_MUL) || (f == FU_DIV);
  endfunction

  always_comb begin
    int nrob, nreg, nint, nmem, nfp;
    rn_accept = 2'd0;
    nrob = 0; nreg = 0; nint = 0; nmem = 0; nfp = 0;
    for (int i = 0; i < 2; i++) begin
      int r2, g2, i2, m2, f2;
      r2 = nrob + 1;
      g2 = nreg + (dr_uop[i].rd_en ? 1 : 0);
      i2 = nint + (is_int_fu(dr_uop[i].fu) ? 1 : 0);
      m2 = nmem + (dr_uop[i].fu == FU_MEM ? 1 : 0);
      f2 = nfp  + (dr_uop[i].fu == FU_FPU ? 1 : 0);
      if (dr_valid[i] && rn_accept == 2'(i) && !flush &&
          r2 <= int'(rob_free) && g2 <= int'(free_regs) && i2 <= int'(iqi_free) &&
          m2 <= int'(memq_free) && f2 <= int'(iqf_free)) begin
        rn_accept = 2'(i + 1);
        nrob = r2; nreg = g2; nint = i2; nmem = m2; nfp = f2;
      end
    end
  end

  kz_rename u_rn (
    .clk, .rst_n, .flush(flush),
    .in_valid(dr_valid), .in_uop(dr_uop), .acc(rn_accept), .free_cnt(free_regs),
    .out_uop(rn_uop), .out_rdy(rn_rdy),
    .wk_valid, .wk_tag,
    .cm_valid, .cm_rd_en, .cm_rd_fp, .cm_rd, .cm_pdst, .cm_old,
    .busy_o()
  );

  // dispatched uops with ROB index
  uop_t  ds_uop [2];
  logic [1:0] ds_valid;
  always_comb begin
    for (int i = 0; i < 2; i++) begin
      ds_uop[i] = rn_uop[i];
      ds_uop[i].rob_idx = rob_tail + ROB_W'(i);
      ds_valid[i] = (rn_accept > i);
    end
  end

  logic [1:0] enq_int, enq_fp, enq_mem;
  always_comb begin
    for (int i = 0; i < 2; i++) begin
      enq_int[i] = ds_valid[i] && is_int_fu(ds_uop[i].fu);
      enq_fp[i]  = ds_valid[i] && ds_uop[i].fu == FU_FPU;
      enq_mem[i] = ds_valid[i] && ds_uop[i].fu == FU_MEM;
    end
  end

  // ======================================================================
  // ROB
  // ======================================================================
  localparam int NCMPL = 7;
  cmpl_t cmpl [NCMPL];
  logic [1:0]  hd_valid;
  uop_t        hd_uop [2];
  logic        hd_done [2], hd_exc [2], hd_mispred [2], hd_taken [2];
  logic [5:0]  hd_cause [2];
  logic [63:0] hd_tval [2], hd_target [2];
  logic [4:0]  hd_fflags [2];
  logic [1:0]  commit_cnt;

  kz_rob #(.NCMPL(NCMPL)) u_rob (
    .clk, .rst_n, .flush(flush),
    .al_valid(ds_valid), .al_uop(ds_uop), .tail(rob_tail), .free_cnt(rob_free),
    .cm(cmpl),
    .head(rob_head), .hd_valid, .hd_uop, .hd_done, .hd_exc, .hd_cause, .hd_tval,
    .hd_mispred, .hd_taken, .hd_target, .hd_fflags,
    .commit_cnt, .count(rob_count)
  );

  // ======================================================================
  // Physical register file + bypass
  // ======================================================================
  logic [63:0] prf [NUM_PREG];

  function automatic logic [63:0] rd_op(input logic [PREG_W-1:0] p);
    logic [63:0] v;
    v = prf[p];
    for (int k = 0; k < NUM_WB; k++)
      if (wbb[k].valid && wbb[k].wen && wbb[k].pdst == p) v = wbb[k].data;
    if (p == '0) v = '0;
    return v;
  endfunction

  always_ff @(posedge clk) begin
    for (int k = 0; k < NUM_WB; k++)
      if (wbb[k].valid && wbb[k].wen && wbb[k].pdst != '0) prf[wbb[k].pdst] <= wbb[k].data;
  end
  initial for (int i = 0; i < NUM_PREG; i++) prf[i] = '0;

  // ======================================================================
  // Integer issue queue (2 ports)
  // ======================================================================
  logic        iq_iss_v [2];
  uop_t        iq_iss_u [2];
  logic [7:0]  port_fu_ok [2];
  logic        port_en [2];
  logic        div_busy;
  logic        r0v, r1v;
  uop_t        r0u, r1u;

  always_comb begin
    port_fu_ok[0] = '0;
    port_fu_ok[0][FU_ALU] = 1'b1;
    port_fu_ok[0][FU_BRU] = 1'b1;
    port_fu_ok[0][FU_MUL] = 1'b1;
    port_fu_ok[0][FU_DIV] = !div_busy && !(r0v && r0u.fu == FU_DIV);
    port_fu_ok[1] = '0;
    port_fu_ok[1][FU_ALU] = 1'b1;
    port_en[0] = 1'b1;
    port_en[1] = 1'b1;
  end

  kz_iq #(.N(IQ_INT), .P(2)) u_iqi (
    .clk, .rst_n, .flush(flush), .rob_head(rob_head),
    .enq_valid(enq_int), .enq_uop(ds_uop), .enq_rdy(rn_rdy), .free_cnt(iqi_free),
    .wk_valid, .wk_tag,
    .port_fu_ok, .port_en, .iss_valid(iq_iss_v), .iss_uop(iq_iss_u)
  );

  // early wakeup for single-cycle ops
  assign wk_valid[0] = iq_iss_v[0] && iq_iss_u[0].rd_en && (iq_iss_u[0].fu == FU_ALU || iq_iss_u[0].fu == FU_BRU) && !flush;
  assign wk_tag[0]   = iq_iss_u[0].pdst;
  assign wk_valid[1] = iq_iss_v[1] && iq_iss_u[1].rd_en && !flush;
  assign wk_tag[1]   = iq_iss_u[1].pdst;

  // ---------------- R stage ----------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin r0v <= 0; r1v <= 0; r0u <= '0; r1u <= '0; end
    else if (flush) begin r0v <= 0; r1v <= 0; end
    else begin
      r0v <= iq_iss_v[0]; r0u <= iq_iss_u[0];
      r1v <= iq_iss_v[1]; r1u <= iq_iss_u[1];
    end
  end

  logic [63:0] r0_rs1, r0_rs2, r1_rs1, r1_rs2;
  assign r0_rs1 = rd_op(r0u.prs1);
  assign r0_rs2 = rd_op(r0u.prs2);
  assign r1_rs1 = rd_op(r1u.prs1);
  assign r1_rs2 = rd_op(r1u.prs2);

  // ---------------- X stage ----------------
  logic        x0v, x1v;
  uop_t        x0u, x1u;
  logic [63:0] x0a, x0b, x1a, x1b;   // raw rs1/rs2 values

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin x0v <= 0; x1v <= 0; x0u <= '0; x1u <= '0; x0a <= '0; x0b <= '0; x1a <= '0; x1b <= '0; end
    else if (flush) begin x0v <= 0; x1v <= 0; end
    else begin
      x0v <= r0v && (r0u.fu == FU_ALU || r0u.fu == FU_BRU);
      x0u <= r0u; x0a <= r0_rs1; x0b <= r0_rs2;
      x1v <= r1v; x1u <= r1u; x1a <= r1_rs1; x1b <= r1_rs2;
    end
  end

  logic [63:0] x0_alu, x1_alu;
  kz_alu u_alu0 (.op(x0u.op), .word(x0u.word),
                 .a(x0u.src1_pc ? x0u.pc : x0a), .b(x0u.src2_imm ? x0u.imm : x0b), .y(x0_alu));
  kz_alu u_alu1 (.op(x1u.op), .word(x1u.word),
                 .a(x1u.src1_pc ? x1u.pc : x1a), .b(x1u.src2_imm ? x1u.imm : x1b), .y(x1_alu));

  logic        br_taken, br_misp;
  logic [63:0] br_next, br_link;
  kz_bru u_bru (.op(x0u.op), .a(x0a), .b(x0b), .pc(x0u.pc), .imm(x0u.imm), .rvc(x0u.rvc),
                .pred_taken(x0u.pred_taken), .pred_target(x0u.pred_target),
                .taken(br_taken), .next_pc(br_next), .link(br_link), .mispredict(br_misp));

  logic x0_is_br;
  assign x0_is_br = (x0u.fu == FU_BRU);

  assign wbb[0].valid   = x0v && !flush;
  assign wbb[0].pdst    = x0u.pdst;
  assign wbb[0].wen     = x0u.rd_en;
  assign wbb[0].data    = x0_is_br ? br_link : x0_alu;
  assign wbb[0].rob_idx = x0u.rob_idx;

  assign wbb[1].valid   = x1v && !flush;
  assign wbb[1].pdst    = x1u.pdst;
  assign wbb[1].wen     = x1u.rd_en;
  assign wbb[1].data    = x1_alu;
  assign wbb[1].rob_idx = x1u.rob_idx;

  always_comb begin
    cmpl[0] = '0;
    cmpl[0].valid      = x0v && !flush;
    cmpl[0].rob_idx    = x0u.rob_idx;
    cmpl[0].mispredict = x0_is_br && br_misp;
    cmpl[0].taken      = x0_is_br && br_taken;
    cmpl[0].target     = br_next;
    cmpl[1] = '0;
    cmpl[1].valid      = x1v && !flush;
    cmpl[1].rob_idx    = x1u.rob_idx;
  end

  // ---------------- early mispredict redirect ----------------
  logic             pend_v;
  logic [ROB_W-1:0] pend_idx;
  always_comb begin
    logic [ROB_W-1:0] age_x, age_p;
    age_x = x0u.rob_idx - rob_head;
    age_p = pend_idx - rob_head;
    bk_redirect    = x0v && x0_is_br && br_misp && !flush && (!pend_v || age_x < age_p);
    bk_redirect_pc = br_next;
    // indirect-jump target training
    x_btb_upd        = bk_redirect && x0u.op == BR_JALR && x0u.cf != CF_RET;
    x_btb_upd_pc     = x0u.pc;
    x_btb_upd_target = br_next;
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin pend_v <= 1'b0; pend_idx <= '0; end
    else if (flush) pend_v <= 1'b0;
    else if (bk_redirect) begin pend_v <= 1'b1; pend_idx <= x0u.rob_idx; end
  end

  // ---------------- MUL / DIV (fed from R stage of port 0) ----------------
  logic mul_ev;
  logic [PREG_W-1:0] mul_et;
  kz_mul u_mul (
    .clk, .rst_n, .flush,
    .in_valid(r0v && r0u.fu == FU_MUL), .in_op(r0u.op), .in_word(r0u.word),
    .in_a(r0_rs1), .in_b(r0_rs2), .in_pdst(r0u.pdst), .in_wen(r0u.rd_en), .in_rob(r0u.rob_idx),
    .out(wbb[2]), .early_valid(mul_ev), .early_tag(mul_et)
  );
  assign wk_valid[2] = mul_ev;
  assign wk_tag[2]   = mul_et;

  kz_div u_div (
    .clk, .rst_n, .flush,
    .in_valid(r0v && r0u.fu == FU_DIV && !flush), .in_op(r0u.op), .in_word(r0u.word),
    .in_a(r0_rs1), .in_b(r0_rs2), .in_pdst(r0u.pdst), .in_wen(r0u.rd_en), .in_rob(r0u.rob_idx),
    .busy(div_busy), .out(wbb[3])
  );
  assign wk_valid[3] = wbb[3].valid && wbb[3].wen;
  assign wk_tag[3]   = wbb[3].pdst;

  always_comb begin
    cmpl[2] = '0; cmpl[2].valid = wbb[2].valid; cmpl[2].rob_idx = wbb[2].rob_idx;
    cmpl[3] = '0; cmpl[3].valid = wbb[3].valid; cmpl[3].rob_idx = wbb[3].rob_idx;
  end

  // ======================================================================
  // LSU + D-cache + PTW
  // ======================================================================
  logic        lsu_r_valid;
  uop_t        lsu_r_uop;
  logic        dc_ld_req, dc_ld_hit, dc_st_req, dc_st_done;
  logic [55:0] dc_ld_addr, dc_st_addr;
  logic [63:0] dc_ld_data, dc_st_data;
  logic [7:0]  dc_st_mask;
  logic [1:0]  st_commit;
  logic        clear_resv, stq_empty, head_locked;
  logic        ptw_m_req, ptw_m_gnt, ptw_m_rvalid;
  logic [63:0] ptw_m_addr, ptw_m_rdata;
  logic        dc_flush_req, dc_flush_done;

  kz_lsu u_lsu (
    .clk, .rst_n, .flush, .rob_head,
    .enq_valid(enq_mem), .enq_uop(ds_uop), .enq_rdy(rn_rdy), .memq_free,
    .wk_valid, .wk_tag,
    .r_valid(lsu_r_valid), .r_uop(lsu_r_uop), .r_rs1(rd_op(lsu_r_uop.prs1)), .r_rs2(rd_op(lsu_r_uop.prs2)),
    .priv, .sv39, .mprv, .mpp, .sum, .mxr, .tlb_flush,
    .ptw_req(ptw_d_req), .ptw_vpn(ptw_d_vpn),
    .ptw_rsp_valid, .ptw_rsp_is_d, .ptw_rsp_pf, .ptw_rsp_af, .ptw_rsp_vpn, .ptw_rsp_ppn,
    .ptw_rsp_level, .ptw_rsp_perm,
    .dc_ld_req, .dc_ld_addr, .dc_ld_hit, .dc_ld_data,
    .dc_st_req, .dc_st_addr, .dc_st_data, .dc_st_mask, .dc_st_done,
    .io_req, .io_we, .io_addr, .io_wdata, .io_mask, .io_gnt, .io_rvalid, .io_rdata,
    .wb(wbb[4]), .cmpl_a(cmpl[4]), .cmpl_m(cmpl[5]),
    .st_commit, .clear_resv, .stq_empty, .head_locked,
    .dbg_st_valid, .dbg_st_addr, .dbg_st_data
  );
  assign wk_valid[4] = wbb[4].valid && wbb[4].wen;
  assign wk_tag[4]   = wbb[4].pdst;

  kz_dcache u_dc (
    .clk, .rst_n,
    .ld_req(dc_ld_req), .ld_addr(dc_ld_addr), .ld_hit(dc_ld_hit), .ld_data(dc_ld_data),
    .ptw_req(ptw_m_req), .ptw_addr(ptw_m_addr[55:0]), .ptw_gnt(ptw_m_gnt), .ptw_rvalid(ptw_m_rvalid),
    .ptw_rdata(ptw_m_rdata),
    .st_req(dc_st_req), .st_addr(dc_st_addr), .st_data(dc_st_data), .st_mask(dc_st_mask), .st_done(dc_st_done),
    .flush_req(dc_flush_req), .flush_done(dc_flush_done),
    .mem_req(dc_req), .mem_we(dc_we), .mem_addr(dc_addr), .mem_wdata(dc_wdata),
    .mem_gnt(dc_gnt), .mem_rvalid(dc_rvalid), .mem_rdata(dc_rdata)
  );

  kz_ptw u_ptw (
    .clk, .rst_n, .flush(flush || tlb_flush), .satp_ppn(satp_ppn),
    .i_req(ptw_i_req), .i_vpn(ptw_i_vpn), .d_req(ptw_d_req), .d_vpn(ptw_d_vpn),
    .rsp_valid(ptw_rsp_valid), .rsp_is_d(ptw_rsp_is_d), .rsp_pf(ptw_rsp_pf), .rsp_af(ptw_rsp_af),
    .rsp_vpn(ptw_rsp_vpn), .rsp_ppn(ptw_rsp_ppn), .rsp_level(ptw_rsp_level), .rsp_perm(ptw_rsp_perm),
    .m_req(ptw_m_req), .m_addr(ptw_m_addr), .m_gnt(ptw_m_gnt), .m_rvalid(ptw_m_rvalid), .m_rdata(ptw_m_rdata)
  );

  // ======================================================================
  // FP issue queue + FPU
  // ======================================================================
  logic        fpq_iss_v [1];
  uop_t        fpq_iss_u [1];
  logic [7:0]  fp_fu_ok [1];
  logic        fp_port_en [1];
  logic        fpu_r_free, fpu_r_valid;
  uop_t        fpu_r_uop;

  always_comb begin
    fp_fu_ok[0] = '0;
    fp_fu_ok[0][FU_FPU] = 1'b1;
    fp_port_en[0] = fpu_r_free;
  end

  kz_iq #(.N(IQ_FP), .P(1)) u_iqf (
    .clk, .rst_n, .flush(flush), .rob_head(rob_head),
    .enq_valid(enq_fp), .enq_uop(ds_uop), .enq_rdy(rn_rdy), .free_cnt(iqf_free),
    .wk_valid, .wk_tag,
    .port_fu_ok(fp_fu_ok), .port_en(fp_port_en), .iss_valid(fpq_iss_v), .iss_uop(fpq_iss_u)
  );

  kz_fpu u_fpu (
    .clk, .rst_n, .flush,
    .iss_valid(fpq_iss_v[0]), .iss_uop(fpq_iss_u[0]), .r_free(fpu_r_free),
    .r_valid(fpu_r_valid), .r_uop(fpu_r_uop),
    .r_a(rd_op(fpu_r_uop.prs1)), .r_b(rd_op(fpu_r_uop.prs2)), .r_c(rd_op(fpu_r_uop.prs3)),
    .frm(frm),
    .wb(wbb[5]), .cmpl(cmpl[6])
  );
  assign wk_valid[5] = wbb[5].valid && wbb[5].wen;
  assign wk_tag[5]   = wbb[5].pdst;

  // ======================================================================
  // Commit
  // ======================================================================
  // CSR unit interface
  logic        c_valid, c_we, c_illegal;
  logic [1:0]  c_op;
  logic [11:0] c_addr;
  logic [63:0] c_src, c_rdata;
  logic        t_valid, t_irq;
  logic [5:0]  t_code;
  logic [63:0] t_epc, t_tval, t_pc;
  logic        mret, sret;
  logic [63:0] x_pc;
  logic [1:0]  n_retire;
  logic [4:0]  fflags_acc;
  logic        fs_dirty;

  kz_csr u_csr (
    .clk, .rst_n,
    .c_valid, .c_op, .c_addr, .c_src, .c_we, .c_rdata, .c_illegal,
    .t_valid, .t_irq, .t_code, .t_epc, .t_tval, .t_pc,
    .mret, .sret, .x_pc,
    .n_retire, .fflags_acc, .fs_dirty,
    .mtip, .msip, .meip, .seip, .mtime,
    .irq_take, .irq_code,
    .priv, .sv39, .satp_ppn, .mprv, .mpp, .sum, .mxr, .fs_off, .frm, .tvm, .tw, .tsr
  );

  typedef enum logic [1:0] { SY_IDLE, SY_DFLUSH, SY_DONE } sy_e;
  sy_e sy_st;

  logic        sys_wb;
  logic [63:0] sys_wdata;

  always_comb begin
    uop_t h0, h1;
    logic c0, c1;
    h0 = hd_uop[0];
    h1 = hd_uop[1];

    commit_cnt = 2'd0;
    flush = 1'b0; fe_redirect = 1'b0; fe_redirect_pc = '0;
    tlb_flush = 1'b0; ic_flush = 1'b0;
    c_valid = 1'b0; c_op = h0.op[1:0]; c_addr = h0.instr[31:20];
    c_src = h0.rs1_en ? prf[h0.prs1] : h0.imm;
    c_we  = (h0.op[1:0] == 2'd1) || (h0.instr[19:15] != 5'd0);
    t_valid = 1'b0; t_irq = 1'b0; t_code = '0; t_epc = h0.pc; t_tval = '0;
    mret = 1'b0; sret = 1'b0;
    sys_wb = 1'b0; sys_wdata = c_rdata;
    st_commit = 2'd0;
    clear_resv = 1'b0;
    dc_flush_req = 1'b0;
    c0 = 1'b0; c1 = 1'b0;

    if (hd_valid[0]) begin
      if (irq_take && !head_locked && sy_st == SY_IDLE) begin
        t_valid = 1'b1; t_irq = 1'b1; t_code = irq_code; t_tval = '0;
      end else if (h0.fu == FU_SYS && !h0.exc) begin
        unique case (h0.op)
          SYS_CSRRW, SYS_CSRRS, SYS_CSRRC: begin
            c_valid = 1'b1;
            if (c_illegal) begin
              c_valid = 1'b0;
              t_valid = 1'b1; t_code = EXC_ILLEGAL; t_tval = {32'd0, h0.raw};
            end else begin
              c0 = 1'b1;
              sys_wb = h0.rd_en;
              if (c_we) begin
                flush = 1'b1; fe_redirect = 1'b1; fe_redirect_pc = h0.pc + 64'd4;
                if (c_addr == 12'h180) tlb_flush = 1'b1;
              end
            end
          end
          SYS_ECALL: begin
            t_valid = 1'b1; t_code = EXC_ECALL_U + {4'd0, priv};
          end
          SYS_EBREAK: begin
            t_valid = 1'b1; t_code = EXC_BREAKPOINT; t_tval = h0.pc;
          end
          SYS_MRET: begin
            if (priv != PRIV_M) begin t_valid = 1'b1; t_code = EXC_ILLEGAL; t_tval = {32'd0, h0.raw}; end
            else begin
              c0 = 1'b1; mret = 1'b1; clear_resv = 1'b1;
              flush = 1'b1; fe_redirect = 1'b1; fe_redirect_pc = x_pc;
            end
          end
          SYS_SRET: begin
            if (priv == PRIV_U || (priv == PRIV_S && tsr)) begin
              t_valid = 1'b1; t_code = EXC_ILLEGAL; t_tval = {32'd0, h0.raw};
            end else begin
              c0 = 1'b1; sret = 1'b1; clear_resv = 1'b1;
              flush = 1'b1; fe_redirect = 1'b1; fe_redirect_pc = x_pc;
            end
          end
          SYS_WFI: begin
            if (priv == PRIV_U || (priv == PRIV_S && tw)) begin
              t_valid = 1'b1; t_code = EXC_ILLEGAL; t_tval = {32'd0, h0.raw};
            end else c0 = 1'b1;   // implemented as a hint (NOP)
          end
          SYS_FENCE: begin
            if (stq_empty) c0 = 1'b1;
          end
          SYS_FENCEI: begin
            if (sy_st == SY_DONE) begin
              c0 = 1'b1; ic_flush = 1'b1;
              flush = 1'b1; fe_redirect = 1'b1; fe_redirect_pc = h0.pc + 64'd4;
            end else if (sy_st == SY_DFLUSH || stq_empty) begin
              dc_flush_req = 1'b1;
            end
          end
          SYS_SFENCE: begin
            if (priv == PRIV_U || (priv == PRIV_S && tvm)) begin
              t_valid = 1'b1; t_code = EXC_ILLEGAL; t_tval = {32'd0, h0.raw};
            end else if (stq_empty) begin
              c0 = 1'b1; tlb_flush = 1'b1;
              flush = 1'b1; fe_redirect = 1'b1; fe_redirect_pc = h0.pc + 64'd4;
            end
          end
          default: begin
            t_valid = 1'b1; t_code = EXC_ILLEGAL; t_tval = {32'd0, h0.raw};
          end
        endcase
      end else if (hd_done[0]) begin
        if (hd_exc[0]) begin
          t_valid = 1'b1; t_code = hd_cause[0]; t_tval = hd_tval[0];
        end else begin
          c0 = 1'b1;
          if (hd_mispred[0]) begin
            flush = 1'b1;
          end else if (hd_valid[1] && hd_done[1] && !hd_exc[1] && h1.fu != FU_SYS &&
                       !(h0.cf != CF_NONE && h1.cf != CF_NONE)) begin
            c1 = 1'b1;
            if (hd_mispred[1]) flush = 1'b1;
          end
        end
      end
    end

    if (t_valid) begin
      flush = 1'b1; fe_redirect = 1'b1; fe_redirect_pc = t_pc; clear_resv = 1'b1;
      c0 = 1'b0; c1 = 1'b0;
    end

    commit_cnt = c1 ? 2'd2 : (c0 ? 2'd1 : 2'd0);
    st_commit  = 2'((c0 && h0.fu == FU_MEM && h0.op == MEM_STORE) ? 1 : 0) +
                 2'((c1 && h1.fu == FU_MEM && h1.op == MEM_STORE) ? 1 : 0);
  end

  // rename / CSR retirement info
  logic [4:0] ffa;
  logic       fsd;
  always_comb begin
    cm_valid = {commit_cnt == 2'd2, commit_cnt != 2'd0};
    ffa = '0; fsd = 1'b0;
    for (int i = 0; i < 2; i++) begin
      cm_rd_en[i] = hd_uop[i].rd_en;
      cm_rd_fp[i] = hd_uop[i].rd_fp;
      cm_rd[i]    = hd_uop[i].rd;
      cm_pdst[i]  = hd_uop[i].pdst;
      cm_old[i]   = hd_uop[i].old_pdst;
      if (cm_valid[i]) begin
        ffa |= hd_fflags[i];
        if (hd_uop[i].rd_en && hd_uop[i].rd_fp) fsd = 1'b1;
      end
    end
    n_retire   = commit_cnt;
    fflags_acc = ffa;
    fs_dirty   = fsd;
  end

  // predictor training at commit (one control-flow instruction per cycle)
  always_comb begin
    bp_c_valid = 1'b0; bp_c_pc = '0; bp_c_cf = CF_NONE; bp_c_taken = 1'b0; bp_c_rvc = 1'b0;
    for (int i = 1; i >= 0; i--) begin
      if (cm_valid[i] && hd_uop[i].cf != CF_NONE) begin
        bp_c_valid = 1'b1; bp_c_pc = hd_uop[i].pc; bp_c_cf = hd_uop[i].cf;
        bp_c_taken = hd_taken[i]; bp_c_rvc = hd_uop[i].rvc;
      end
    end
  end

  // SYS writeback (CSR read value)
  assign wbb[6].valid   = sys_wb && !t_valid;
  assign wbb[6].pdst    = hd_uop[0].pdst;
  assign wbb[6].wen     = 1'b1;
  assign wbb[6].data    = sys_wdata;
  assign wbb[6].rob_idx = rob_head;
  assign wk_valid[6] = wbb[6].valid;
  assign wk_tag[6]   = wbb[6].pdst;

  // fence.i state machine
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) sy_st <= SY_IDLE;
    else begin
      unique case (sy_st)
        SY_IDLE:   if (dc_flush_req) sy_st <= dc_flush_done ? SY_DONE : SY_DFLUSH;
        SY_DFLUSH: if (dc_flush_done) sy_st <= SY_DONE;
        SY_DONE:   sy_st <= SY_IDLE;
        default:   sy_st <= SY_IDLE;
      endcase
    end
  end

`ifdef KZ_DEBUG
  logic [15:0] stall_cnt;
  always_ff @(posedge clk) begin
    if (commit_cnt != 0 || t_valid) stall_cnt <= '0; else stall_cnt <= stall_cnt + 1;
    for (int i = 0; i < 2; i++)
      if (cm_valid[i] && hd_mispred[i] && hd_uop[i].op == BR_JALR && hd_uop[i].fu == FU_BRU)
        $display("JMISP pc=%h cf=%0d pred_t=%b pred_tgt=%h actual=%h", hd_uop[i].pc, hd_uop[i].cf,
                 hd_uop[i].pred_taken, hd_uop[i].pred_target, hd_target[i]);
    if (stall_cnt == 16'd2000)
      $display("%0t COMMIT STALL: head pc=%h fu=%0d op=%0d done=%b rob_cnt=%0d stq_empty=%b sy=%0d",
               $time, hd_uop[0].pc, hd_uop[0].fu, hd_uop[0].op, hd_done[0], rob_count, stq_empty, sy_st);
  end
`endif

  // ======================================================================
  // Performance counters & debug
  // ======================================================================
  assign dbg_commit = commit_cnt;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      perf_cycles <= '0; perf_instret <= '0; perf_cond_br <= '0; perf_cond_misp <= '0;
      perf_jalr <= '0; perf_jalr_misp <= '0; perf_dec_redirect <= '0;
    end else begin
      perf_cycles  <= perf_cycles + 1;
      perf_instret <= perf_instret + 64'(commit_cnt);
      for (int i = 0; i < 2; i++) begin
        if (cm_valid[i] && hd_uop[i].cf == CF_BR) begin
          perf_cond_br <= perf_cond_br + 1;
          if (hd_mispred[i]) perf_cond_misp <= perf_cond_misp + 1;
        end
        if (cm_valid[i] && (hd_uop[i].cf == CF_JALR || hd_uop[i].cf == CF_RET ||
                            (hd_uop[i].cf == CF_CALL && hd_uop[i].op == BR_JALR))) begin
          perf_jalr <= perf_jalr + 1;
          if (hd_mispred[i]) perf_jalr_misp <= perf_jalr_misp + 1;
        end
      end
      if (dec_redirect) perf_dec_redirect <= perf_dec_redirect + 1;
    end
  end

`ifdef KZ_TRACE
  import "DPI-C" function void kz_trace_commit(input longint pc, input int insn, input int rvc,
                                               input int rd_en, input int rd_fp, input int rd,
                                               input longint wdata, input int priv_lvl);
  import "DPI-C" function void kz_trace_trap(input longint epc, input int cause, input int irq,
                                             input longint tval);
  always_ff @(posedge clk) begin
    if (rst_n) begin
      for (int i = 0; i < 2; i++) begin
        if (cm_valid[i]) begin
          logic [63:0] v;
          v = (i == 0 && sys_wb) ? sys_wdata : prf[hd_uop[i].pdst];
          if (hd_uop[i].pdst == '0) v = '0;
          kz_trace_commit(hd_uop[i].pc, hd_uop[i].raw, int'(hd_uop[i].rvc), int'(hd_uop[i].rd_en),
                          int'(hd_uop[i].rd_fp), int'(hd_uop[i].rd), v, int'(priv));
        end
      end
      if (t_valid) kz_trace_trap(t_epc, int'(t_code), int'(t_irq), t_tval);
    end
  end
`endif
endmodule
