// ============================================================================
// Kuzgun core top (width-parameterized, see kz_pkg Configuration)
// ============================================================================
module kz_core
  import kz_pkg::*;
(
  input  logic         clk,
  input  logic         rst_n,
  input  mem_cfg_t     mem_cfg,
  // memory ports
  output line_req_t    ic_req,
  input  line_rsp_t    ic_rsp,
  output line_req_t    dc_req,
  input  line_rsp_t    dc_rsp,
  // D$ coherence channels (COH: instead of dc_req / dc_rsp)
  output coh_a_t       dc_a,
  input  logic         dc_a_rdy,
  input  coh_b_t       dc_b,
  output logic         dc_b_rdy,
  output coh_c_t       dc_c,
  input  logic         dc_c_rdy,
  input  coh_d_t       dc_d,
  output logic         dc_d_rdy,
  output coh_e_t       dc_e,
  input  logic         dc_e_rdy,
  output io_req_t      io_req,
  input  io_rsp_t      io_rsp,
  // interrupts / time
  input  logic         mtip,
  input  logic         msip,
  input  logic         meip,
  input  logic         seip,
  input  logic [63:0]  mtime,
  input  logic [HID_W-1:0] hartid,
  // debug
  output logic         dbg_st_valid,
  output logic [55:0]  dbg_st_addr,
  output logic [63:0]  dbg_st_data,
  output logic [7:0]   dbg_st_mask,
  output logic         wfi_wait,     // a WFI at the ROB head is waiting (simulation fast-forward)
  output perf_t        perf
);
  // ======================================================================
  // CSR state & global control
  // ======================================================================
  csr_state_t  csr;
  logic        irq_take;
  logic [5:0]  irq_code;
  logic        irq_pend_local;
  // WFI: waits at the ROB head until an interrupt is pending in mip & mie
  // (regardless of the global enables), or WFI_TIMEOUT cycles pass
  localparam int WFI_TIMEOUT = 1 << 16;
  logic [16:0] wfi_cnt;

  logic        flush;              // backend flush (from commit)
  redirect_t   fe_redirect;        // frontend redirect from commit
  redirect_t   bk_redirect;        // early mispredict redirect (execute)
  redirect_t   dec_redirect;       // decode-stage redirect
  logic        tlb_flush, ic_flush;

  // ======================================================================
  // Frontend
  // ======================================================================
  ptw_req_t     ptw_i_req, ptw_d_req;
  ptw_rsp_t     ptw_rsp;
  btb_upd_t     btb_upd, d_btb_upd, x_btb_upd;
  logic         fq_valid [FQ_WIN];
  fetch_entry_t fq       [FQ_WIN];
  logic         bp_ready;          // the predictors can take a committed control-flow instruction
  logic         fq_in_v [FETCH_SLOTS];
  fetch_entry_t fq_in   [FETCH_SLOTS];
  logic [DEC_CW-1:0] fq_deq;
  redirect_t    f_redirect;
  logic         fe_ic_stall, fe_itlb_stall;
  logic [ROB_SIZE-1:0] lsu_miss_rob, lsu_tlb_rob, lsu_opnd_rob, lsu_queue_rob;

  always_comb begin
    f_redirect.valid = fe_redirect.valid || bk_redirect.valid || dec_redirect.valid;
    f_redirect.pc    = fe_redirect.valid ? fe_redirect.pc :
                       (bk_redirect.valid ? bk_redirect.pc : dec_redirect.pc);
    btb_upd = x_btb_upd.valid ? x_btb_upd : d_btb_upd;
  end

  kz_frontend u_fe (
    .clk, .rst_n, .mem_cfg,
    .redirect(f_redirect), .ic_flush(ic_flush), .tlb_flush(tlb_flush), .csr(csr),
    .ptw_req(ptw_i_req), .ptw_rsp(ptw_rsp),
    .mem_req(ic_req), .mem_rsp(ic_rsp),
    .btb_upd(btb_upd),
    .fq_valid, .fq, .fq_deq, .fq_in_v, .fq_in,
    .stat_ic_stall(fe_ic_stall), .stat_itlb_stall(fe_itlb_stall)
  );

  // ======================================================================
  // Decode
  // ======================================================================
  logic              dr_valid [DEC_W];
  uop_t              dr_uop   [DEC_W];
  logic [DEC_CW-1:0] rn_accept;
  bp_commit_t        bp_commit;
  logic [2:0]        pred_src;

  kz_decode u_dec (
    .clk, .rst_n,
    .fq_valid, .fq, .fq_deq,
    .fs_off(csr.fs_off), .ext_en(EXT_IMPL),
    .flush(flush), .bk_redirect(bk_redirect.valid),
    .dec_redirect,
    .btb_upd(d_btb_upd),
    .bp_commit, .bp_ready, .fq_in_v, .fq_in, .bp_1rd(mem_cfg.bp_1rd), .bp_static(mem_cfg.bp_static),
    .dr_valid, .dr_uop, .rn_accept,
    .pred_src
  );

  // ======================================================================
  // Wakeup / writeback buses
  // ======================================================================
  logic [NUM_WAKE-1:0] wk_valid;
  logic [PREG_W-1:0]   wk_tag [NUM_WAKE];
  wb_t                 wbb [NUM_WB];
  cmpl_t               cmpl [NCMPL];

  // ======================================================================
  // Rename + dispatch
  // ======================================================================
  logic [PREG_W:0]  free_regs;
  uop_t             rn_uop [DEC_W];
  logic [2:0]       rn_rdy [DEC_W];
  logic [ROB_W-1:0] rob_tail, rob_head;
  logic [ROB_W:0]   rob_free, rob_count;
  logic [$clog2(IQ_INT):0] iqi_free;
  logic [$clog2(IQ_FP):0]  iqf_free;
  logic [MEMQ_W:0]  memq_free;
  commit_t          cm [COMMIT_W];

  function automatic logic is_int_fu(input fu_e f);
    return (f == FU_ALU) || (f == FU_BRU) || (f == FU_MUL) || (f == FU_DIV);
  endfunction

  // in-order acceptance: a prefix of the decode register that fits
  always_comb begin
    int nrob, nreg, nint, nmem, nfp;
    logic ok;
    rn_accept = '0;
    nrob = 0; nreg = 0; nint = 0; nmem = 0; nfp = 0;
    ok = !flush;
    for (int i = 0; i < DEC_W; i++) begin
      nrob += 1;
      nreg += dr_uop[i].rd_en ? 1 : 0;
      nint += is_int_fu(dr_uop[i].fu) ? 1 : 0;
      nmem += (dr_uop[i].fu == FU_MEM) ? 1 : 0;
      nfp  += (dr_uop[i].fu == FU_FPU) ? 1 : 0;
      ok = ok && dr_valid[i] && nrob <= int'(rob_free) && nreg <= int'(free_regs) &&
           nint <= int'(iqi_free) && nmem <= int'(memq_free) && nfp <= int'(iqf_free);
      if (ok) rn_accept = DEC_CW'(i + 1);
    end
  end

  kz_rename u_rn (
    .clk, .rst_n, .flush(flush),
    .in_valid(dr_valid), .in_uop(dr_uop), .acc(rn_accept), .free_cnt(free_regs),
    .out_uop(rn_uop), .out_rdy(rn_rdy),
    .wk_valid, .wk_tag,
    .cm(cm)
  );

  uop_t ds_uop   [DEC_W];
  logic ds_valid [DEC_W];
  logic enq_int  [DEC_W], enq_fp [DEC_W], enq_mem [DEC_W];
  always_comb begin
    for (int i = 0; i < DEC_W; i++) begin
      ds_uop[i] = rn_uop[i];
      ds_uop[i].rob_idx = rob_tail + ROB_W'(i);
      ds_valid[i] = (i < int'(rn_accept));
      enq_int[i]  = ds_valid[i] && is_int_fu(ds_uop[i].fu);
      enq_fp[i]   = ds_valid[i] && ds_uop[i].fu == FU_FPU;
      enq_mem[i]  = ds_valid[i] && ds_uop[i].fu == FU_MEM;
    end
  end

  // ======================================================================
  // ROB
  // ======================================================================
  logic                 hd_valid [COMMIT_W];
  rob_entry_t           hd       [COMMIT_W];
  logic [COMMIT_CW-1:0] commit_cnt;

  kz_rob u_rob (
    .clk, .rst_n, .flush(flush),
    .al_valid(ds_valid), .al_uop(ds_uop), .tail(rob_tail), .free_cnt(rob_free),
    .cm(cmpl),
    .head(rob_head), .hd_valid, .hd,
    .commit_cnt, .count(rob_count)
  );

  // ======================================================================
  // Physical register file + bypass network
  // ======================================================================
  logic [63:0] prf [NUM_PREG];

  // skip: a writeback bus left out of the bypass (bit per bus)
  function automatic logic [63:0] rd_op(input logic [PREG_W-1:0] p, input logic [NUM_WB-1:0] skip = '0);
    logic [63:0] v;
    v = prf[p];
    for (int k = 0; k < NUM_WB; k++)
      if (!skip[k] && wbb[k].valid && wbb[k].wen && wbb[k].pdst == p) v = wbb[k].data;
    if (p == '0) v = '0;
    return v;
  endfunction

  always_ff @(posedge clk) begin
    for (int k = 0; k < NUM_WB; k++)
      if (wbb[k].valid && wbb[k].wen && wbb[k].pdst != '0) prf[wbb[k].pdst] <= wbb[k].data;
  end
  initial for (int i = 0; i < NUM_PREG; i++) prf[i] = '0;

  // ======================================================================
  // Integer issue queue: INT_PORTS ports
  //   port 0: ALU + BRU + MUL + DIV,  ports 1..: ALU
  // ======================================================================
  logic        iq_iss_v [INT_PORTS];
  uop_t        iq_iss_u [INT_PORTS];
  logic [7:0]  port_fu_ok [INT_PORTS];
  logic        port_en [INT_PORTS];
  logic        div_busy;
  logic        rv [INT_PORTS];
  uop_t        ru [INT_PORTS];

  always_comb begin
    for (int p = 0; p < INT_PORTS; p++) begin
      port_fu_ok[p] = '0;
      port_fu_ok[p][FU_ALU] = 1'b1;
      port_en[p] = 1'b1;
    end
    port_fu_ok[0][FU_BRU] = 1'b1;
    port_fu_ok[0][FU_MUL] = 1'b1;
    port_fu_ok[0][FU_DIV] = !div_busy && !(rv[0] && ru[0].fu == FU_DIV);
  end

  kz_iq #(.N(IQ_INT), .P(INT_PORTS)) u_iqi (
    .clk, .rst_n, .flush(flush), .rob_head(rob_head),
    .enq_valid(enq_int), .enq_uop(ds_uop), .enq_rdy(rn_rdy), .free_cnt(iqi_free),
    .wk_valid, .wk_tag,
    .port_fu_ok, .port_en, .iss_valid(iq_iss_v), .iss_uop(iq_iss_u)
  );

  // early wakeup for single-cycle ops (broadcast at issue)
  for (genvar p = 0; p < INT_PORTS; p++) begin : g_ewk
    assign wk_valid[p] = iq_iss_v[p] && iq_iss_u[p].rd_en && !flush &&
                         (iq_iss_u[p].fu == FU_ALU || iq_iss_u[p].fu == FU_BRU);
    assign wk_tag[p]   = iq_iss_u[p].pdst;
  end

  // ---------------- R / X stages ----------------
  logic [63:0] r_rs1 [INT_PORTS], r_rs2 [INT_PORTS];
  logic        xv [INT_PORTS];
  uop_t        xu [INT_PORTS];
  logic [63:0] xa [INT_PORTS], xb [INT_PORTS];   // raw rs1/rs2 values
  logic [63:0] x_alu [INT_PORTS];

  for (genvar p = 0; p < INT_PORTS; p++) begin : g_ip
    assign r_rs1[p] = rd_op(ru[p].prs1);
    assign r_rs2[p] = rd_op(ru[p].prs2);

    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin rv[p] <= 1'b0; ru[p] <= '0; xv[p] <= 1'b0; xu[p] <= '0; xa[p] <= '0; xb[p] <= '0; end
      else if (flush) begin rv[p] <= 1'b0; xv[p] <= 1'b0; end
      else begin
        rv[p] <= iq_iss_v[p]; ru[p] <= iq_iss_u[p];
        xv[p] <= rv[p] && (ru[p].fu == FU_ALU || ru[p].fu == FU_BRU);
        xu[p] <= ru[p]; xa[p] <= r_rs1[p]; xb[p] <= r_rs2[p];
      end
    end

    kz_alu u_alu (.op(xu[p].op), .word(xu[p].word), .zext_a(xu[p].zext_a),
                  .a_in(xu[p].src1_pc ? xu[p].pc : xa[p]), .b(xu[p].src2_imm ? xu[p].imm : xb[p]),
                  .y(x_alu[p]));
  end

  // branch unit on port 0
  logic        br_taken, br_misp;
  logic [63:0] br_next, br_link;
  logic        x0_is_br;
  kz_bru u_bru (.op(xu[0].op[4:0]), .a(xa[0]), .b(xb[0]), .pc(xu[0].pc), .imm(xu[0].imm), .rvc(xu[0].rvc),
                .pred_taken(xu[0].pred_taken), .pred_target(xu[0].pred_target),
                .taken(br_taken), .next_pc(br_next), .link(br_link), .mispredict(br_misp));
  assign x0_is_br = (xu[0].fu == FU_BRU);
  // without C (IALIGN=32) a taken branch / jump to a target with bit 1 set
  // raises instruction-address-misaligned on the branch itself
  logic br_misal;
  assign br_misal = !HAS_C && x0_is_br && br_taken && br_next[1];

  for (genvar p = 0; p < INT_PORTS; p++) begin : g_iwb
    always_comb begin
      wbb[p].valid   = xv[p] && !flush;
      wbb[p].pdst    = xu[p].pdst;
      wbb[p].wen     = xu[p].rd_en;
      wbb[p].data    = (p == 0 && x0_is_br) ? br_link : x_alu[p];
      wbb[p].rob_idx = xu[p].rob_idx;
      cmpl[p] = '0;
      cmpl[p].valid   = xv[p] && !flush;
      cmpl[p].rob_idx = xu[p].rob_idx;
      if (p == 0) begin
        cmpl[p].mispredict = x0_is_br && br_misp && !br_misal;
        cmpl[p].taken      = x0_is_br && br_taken;
        cmpl[p].target     = br_next;
        if (br_misal) begin
          cmpl[p].exc = 1'b1; cmpl[p].cause = EXC_IADDR_MISALIGN; cmpl[p].tval = br_next;
        end
      end
    end
  end

  // ---------------- early mispredict redirect ----------------
  logic             pend_v;
  logic [ROB_W-1:0] pend_idx;
  always_comb begin
    logic [ROB_W-1:0] age_x, age_p;
    age_x = xu[0].rob_idx - rob_head;
    age_p = pend_idx - rob_head;
    bk_redirect.valid = xv[0] && x0_is_br && br_misp && !br_misal && !flush && (!pend_v || age_x < age_p);
    bk_redirect.pc    = br_next;
    // indirect-jump target training
    x_btb_upd = '0;
    x_btb_upd.valid  = bk_redirect.valid && xu[0].op == BR_JALR && xu[0].cf != CF_RET;
    x_btb_upd.pc     = xu[0].pc;
    x_btb_upd.target = br_next;
    x_btb_upd.taken  = 1'b1;
    x_btb_upd.hit    = xu[0].btb_hit;
    x_btb_upd.way    = xu[0].btb_way;
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin pend_v <= 1'b0; pend_idx <= '0; end
    else if (flush) pend_v <= 1'b0;
    else if (bk_redirect.valid) begin pend_v <= 1'b1; pend_idx <= xu[0].rob_idx; end
  end

  // ---------------- MUL / DIV (fed from the R stage of port 0) ----------------
  logic              mul_ev;
  logic [PREG_W-1:0] mul_et;
  if (HAS_M) begin : g_muldiv
    kz_mul u_mul (
      .clk, .rst_n, .flush,
      .in_valid(rv[0] && ru[0].fu == FU_MUL), .in_op(ru[0].op[4:0]), .in_word(ru[0].word),
      .in_a(r_rs1[0]), .in_b(r_rs2[0]), .in_pdst(ru[0].pdst), .in_wen(ru[0].rd_en), .in_rob(ru[0].rob_idx),
      .out(wbb[WB_MUL]), .early_valid(mul_ev), .early_tag(mul_et)
    );
    kz_div u_div (
      .clk, .rst_n, .flush,
      .in_valid(rv[0] && ru[0].fu == FU_DIV && !flush), .in_op(ru[0].op[4:0]), .in_word(ru[0].word),
      .in_a(r_rs1[0]), .in_b(r_rs2[0]), .in_pdst(ru[0].pdst), .in_wen(ru[0].rd_en), .in_rob(ru[0].rob_idx),
      .busy(div_busy), .out(wbb[WB_DIV])
    );
  end else begin : g_no_muldiv               // HAS_M = 0: M instructions are illegal
    assign wbb[WB_MUL] = '0; assign wbb[WB_DIV] = '0;
    assign mul_ev = 1'b0; assign mul_et = '0; assign div_busy = 1'b0;
  end
  assign wk_valid[WB_MUL] = mul_ev;
  assign wk_tag[WB_MUL]   = mul_et;
  assign wk_valid[WB_DIV] = wbb[WB_DIV].valid && wbb[WB_DIV].wen;
  assign wk_tag[WB_DIV]   = wbb[WB_DIV].pdst;

  always_comb begin
    cmpl[INT_PORTS]     = '0; cmpl[INT_PORTS].valid     = wbb[WB_MUL].valid; cmpl[INT_PORTS].rob_idx     = wbb[WB_MUL].rob_idx;
    cmpl[INT_PORTS + 1] = '0; cmpl[INT_PORTS + 1].valid = wbb[WB_DIV].valid; cmpl[INT_PORTS + 1].rob_idx = wbb[WB_DIV].rob_idx;
  end

  // ======================================================================
  // LSU + D-cache + PTW
  // ======================================================================
  logic        lsu_r_valid;
  uop_t        lsu_r_uop;
  logic        dc_st_done, dc_st_done_m;
  logic        dc_lk_clr, dc_lost_v, dc_lost2_v;
  logic [49:0] dc_lost_line, dc_lost2_line;
  // D$ load read / response / wait interface
  logic        dc_rq_r_v, dc_rq_r_gnt, dc_rq_m_v, dc_rq_m_gnt;
  logic [11:3] dc_rq_r_idx, dc_rq_m_idx;
  logic        dc_rsp_v, dc_rsp_m, dc_rsp_pa_ok, dc_rsp_hit, dc_rsp_mshr_v, dc_rsp_new, dc_rsp_pf;
  logic [55:0] dc_rsp_pa, dc_wt_addr;
  logic [63:0] dc_rsp_data, dc_wt_data;
  logic [$clog2(DC_MSHR)-1:0] dc_rsp_mshr, dc_wt_mshr;
  logic        dc_wt_req, dc_wt_hit, dc_wt_gone;
  logic        ldw_valid, dc_st_urgent;
  logic [PREG_W-1:0] ldw_tag;
  dc_st_req_t  dc_st;
  logic [COMMIT_CW-1:0] st_commit;
  logic        clear_resv, stq_empty, head_locked;
  logic        ptw_m_req, ptw_m_gnt, ptw_m_rvalid;
  logic [63:0] ptw_m_addr, ptw_m_rdata;
  logic        dc_flush_req, dc_flush_done;
  logic        dc_fill_v;
  logic [$clog2(DC_MSHR)-1:0] dc_fill_id;
  logic [511:0] dc_fill_data;
  logic        dc_pf_req, dc_pf_gnt;
  logic [49:0] dc_pf_line;

  kz_lsu u_lsu (
    .clk, .rst_n, .mem_cfg, .flush, .rob_head,
    .enq_valid(enq_mem), .enq_uop(ds_uop), .enq_rdy(rn_rdy), .memq_free,
    .wk_valid, .wk_tag,
    .r_valid(lsu_r_valid), .r_uop(lsu_r_uop), .r_rs1(rd_op(lsu_r_uop.prs1)), .r_rs2(rd_op(lsu_r_uop.prs2)),
    .csr(csr), .tlb_flush,
    .ptw_req(ptw_d_req), .ptw_rsp(ptw_rsp),
    .dc_rq_r_v, .dc_rq_r_idx, .dc_rq_r_gnt, .dc_rq_m_v, .dc_rq_m_idx, .dc_rq_m_gnt,
    .dc_rsp_v, .dc_rsp_m, .dc_rsp_pa_ok, .dc_rsp_pa, .dc_rsp_hit, .dc_rsp_data,
    .dc_rsp_mshr_v, .dc_rsp_mshr, .dc_rsp_new, .dc_rsp_pf,
    .dc_wt_req, .dc_wt_addr, .dc_wt_hit, .dc_wt_data, .dc_wt_gone, .dc_wt_mshr, .dc_st_urgent,
    .dc_fill_v, .dc_fill_id, .dc_fill_data,
    .dc_pf_req, .dc_pf_line, .dc_pf_gnt,
    .dc_st(dc_st), .dc_st_done, .dc_st_done_m,
    .dc_lk_clr, .dc_lost_v, .dc_lost_line, .dc_lost2_v, .dc_lost2_line,
    .io_req, .io_rsp,
    .wb(wbb[WB_MEM]), .ldw_valid, .ldw_tag, .cmpl_a(cmpl[INT_PORTS + 2]), .cmpl_m(cmpl[INT_PORTS + 3]),
    .st_commit, .clear_resv, .hd_commit(commit_cnt != 0), .stq_empty, .head_locked,
    .stat_miss_rob(lsu_miss_rob), .stat_tlb_rob(lsu_tlb_rob),
    .stat_opnd_rob(lsu_opnd_rob), .stat_queue_rob(lsu_queue_rob),
    .dbg_st_valid, .dbg_st_addr, .dbg_st_data, .dbg_st_mask
  );
  assign wk_valid[WB_MEM] = wbb[WB_MEM].valid && wbb[WB_MEM].wen;
  assign wk_tag[WB_MEM]   = wbb[WB_MEM].pdst;
  assign wk_valid[WK_LDE] = ldw_valid;
  assign wk_tag[WK_LDE]   = ldw_tag;

  kz_dcache #(.SETS(DC_SETS), .WAYS(DC_WAYS)) u_dc (
    .clk, .rst_n,
    .rq_r_v(dc_rq_r_v), .rq_r_idx(dc_rq_r_idx), .rq_r_gnt(dc_rq_r_gnt),
    .rq_m_v(dc_rq_m_v), .rq_m_idx(dc_rq_m_idx), .rq_m_gnt(dc_rq_m_gnt),
    .rsp_v(dc_rsp_v), .rsp_m(dc_rsp_m), .rsp_pa_ok(dc_rsp_pa_ok), .rsp_pa(dc_rsp_pa), .rsp_hit(dc_rsp_hit),
    .rsp_data(dc_rsp_data), .rsp_mshr_v(dc_rsp_mshr_v), .rsp_mshr(dc_rsp_mshr), .rsp_new(dc_rsp_new),
    .rsp_pf(dc_rsp_pf),
    .wt_req(dc_wt_req), .wt_addr(dc_wt_addr), .wt_hit(dc_wt_hit), .wt_data(dc_wt_data), .wt_gone(dc_wt_gone),
    .wt_mshr(dc_wt_mshr),
    .fill_v(dc_fill_v), .fill_id(dc_fill_id), .fill_data(dc_fill_data),
    .pf_req(dc_pf_req), .pf_line(dc_pf_line), .pf_gnt(dc_pf_gnt),
    .ptw_req(ptw_m_req), .ptw_addr(ptw_m_addr[55:0]), .ptw_gnt(ptw_m_gnt), .ptw_rvalid(ptw_m_rvalid),
    .ptw_rdata(ptw_m_rdata),
    .st(dc_st), .st_urgent(dc_st_urgent), .st_done(dc_st_done), .st_done_m(dc_st_done_m),
    .lk_clr(dc_lk_clr), .lost_v(dc_lost_v), .lost_line(dc_lost_line), .lost2_v(dc_lost2_v), .lost2_line(dc_lost2_line),
    .flush_req(dc_flush_req), .flush_done(dc_flush_done),
    .mem_req(dc_req), .mem_rsp(dc_rsp),
    .coh_a(dc_a), .coh_a_rdy(dc_a_rdy), .coh_b(dc_b), .coh_b_rdy(dc_b_rdy), .coh_c(dc_c), .coh_c_rdy(dc_c_rdy),
    .coh_d(dc_d), .coh_d_rdy(dc_d_rdy), .coh_e(dc_e), .coh_e_rdy(dc_e_rdy)
  );

  kz_ptw u_ptw (
    .clk, .rst_n, .flush(flush || tlb_flush), .satp_ppn(csr.satp_ppn), .csr,
    .i_req(ptw_i_req), .d_req(ptw_d_req), .rsp(ptw_rsp),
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

  if (HAS_F) begin : g_fpu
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
      // not from the FPU's own bus: its moves (fmv) put r_a on that bus in
      // the same cycle (a combinational loop through the bypass); FPU
      // results wake their consumers when they are written, so the PRF
      // holds them by the time a consumer reads its operands
      .r_a(rd_op(fpu_r_uop.prs1, NUM_WB'(1) << WB_FPU)), .r_b(rd_op(fpu_r_uop.prs2, NUM_WB'(1) << WB_FPU)),
      .r_c(rd_op(fpu_r_uop.prs3, NUM_WB'(1) << WB_FPU)),
      .frm(csr.frm),
      .wb(wbb[WB_FPU]), .cmpl(cmpl[INT_PORTS + 4])
    );
  end else begin : g_no_fpu                  // HAS_F = 0: FP instructions are illegal
    assign iqf_free = ($clog2(IQ_FP)+1)'(IQ_FP);
    assign fpq_iss_v[0] = 1'b0; assign fpq_iss_u[0] = '0;
    assign fpu_r_free = 1'b1; assign fpu_r_valid = 1'b0; assign fpu_r_uop = '0;
    assign wbb[WB_FPU] = '0; assign cmpl[INT_PORTS + 4] = '0;
  end
  assign wk_valid[WB_FPU] = wbb[WB_FPU].valid && wbb[WB_FPU].wen;
  assign wk_tag[WB_FPU]   = wbb[WB_FPU].pdst;

  // ======================================================================
  // Commit
  // ======================================================================
  logic        c_valid, c_we, c_illegal;
  logic [1:0]  c_op;
  logic [11:0] c_addr;
  logic [63:0] c_src, c_rdata;
  logic        t_valid, t_irq;
  logic [5:0]  t_code;
  logic [63:0] t_epc, t_tval, t_pc;
  logic        mret, sret;
  logic [63:0] x_pc;
  logic [4:0]  fflags_acc;
  logic        fs_dirty;

  kz_csr u_csr (
    .clk, .rst_n,
    .c_valid, .c_op, .c_addr, .c_src, .c_we, .c_rdata, .c_illegal,
    .t_valid, .t_irq, .t_code, .t_epc, .t_tval, .t_pc,
    .mret, .sret, .x_pc,
    .n_retire(commit_cnt), .fflags_acc, .fs_dirty,
    .mtip, .msip, .meip, .seip, .mtime, .hartid,
    .irq_take, .irq_code, .irq_pend_local,
    .state(csr)
  );

  // A CSR write flushes the pipeline only when it can change how younger,
  // already-executed instructions behave: satp (translation), frm/fcsr
  // (dynamic rounding), and mstatus/sstatus when a bit in CSR_FLUSH_MASK
  // actually changes (VS, MPP, FS, XS, MPRV, SUM, MXR, TVM, TW, TSR, UXL/SXL,
  // SBE/MBE).  Interrupt enables, scratch/epc/cause/tval/tvec, delegation,
  // counters and fflags take effect at commit, so they do not flush.
  // Unknown CSRs flush (conservative).
  localparam logic [63:0] CSR_FLUSH_MASK = 64'h0000_003F_007F_FE00;
  logic c_new_flush;
  always_comb begin
    logic [63:0] nv;
    unique case (c_op)
      2'd1:    nv = c_src;
      2'd2:    nv = c_rdata | c_src;
      default: nv = c_rdata & ~c_src;
    endcase
    unique casez (c_addr)
      12'h300, 12'h100: c_new_flush = ((c_rdata ^ nv) & CSR_FLUSH_MASK) != '0;
      12'h001, 12'h104, 12'h105, 12'h106, 12'h140, 12'h141, 12'h142, 12'h143, 12'h144,
      12'h302, 12'h303, 12'h304, 12'h305, 12'h306, 12'h320, 12'h340, 12'h341, 12'h342,
      12'h343, 12'h344, 12'hB00, 12'hB02:
               c_new_flush = 1'b0;
      default: c_new_flush = 1'b1;       // satp, frm, fcsr, anything else
    endcase
  end

  typedef enum logic [1:0] { SY_IDLE, SY_DFLUSH, SY_DONE } sy_e;
  sy_e sy_st;

  logic        sys_wb;
  logic        cvec [COMMIT_W];     // which head entries commit this cycle

  always_comb begin
    rob_uop_t h0;
    logic stop, cf_seen;
    h0 = hd[0].uop;
    stop = 1'b0; cf_seen = 1'b0;      // (defaults: no synthesis loop through them)

    for (int i = 0; i < COMMIT_W; i++) cvec[i] = 1'b0;
    flush = 1'b0; fe_redirect = '0;
    tlb_flush = 1'b0; ic_flush = 1'b0;
    c_valid = 1'b0; c_op = h0.op[1:0]; c_addr = h0.raw[31:20];
    c_src = h0.rs1_en ? prf[h0.prs1] : {59'd0, h0.raw[19:15]};   // CSR*I: zimm
    c_we  = (h0.op[1:0] == 2'd1) || (h0.raw[19:15] != 5'd0);
    t_valid = 1'b0; t_irq = 1'b0; t_code = '0; t_epc = h0.pc; t_tval = '0;
    mret = 1'b0; sret = 1'b0;
    sys_wb = 1'b0;
    clear_resv = 1'b0;
    dc_flush_req = 1'b0;

    if (hd_valid[0]) begin
      // a WFI at the head completes first, so the interrupt is taken after it
      if (irq_take && !head_locked && sy_st == SY_IDLE && !(h0.fu == FU_SYS && h0.op == SYS_WFI && !h0.exc)) begin
        t_valid = 1'b1; t_irq = 1'b1; t_code = irq_code; t_tval = '0;
      end else if (h0.fu == FU_SYS && !h0.exc) begin
        unique case (h0.op)
          SYS_CSRRW, SYS_CSRRS, SYS_CSRRC: begin
            if (c_illegal) begin
              t_valid = 1'b1; t_code = EXC_ILLEGAL; t_tval = {32'd0, h0.raw};
            end else begin
              c_valid = 1'b1;
              cvec[0] = 1'b1;
              sys_wb = h0.rd_en;
              if (c_we && (c_new_flush || mem_cfg.csr_flush_all)) begin
                flush = 1'b1; fe_redirect = '{valid: 1'b1, pc: h0.pc + 64'd4};
                if (c_addr == 12'h180) tlb_flush = 1'b1;
              end
            end
          end
          SYS_ECALL: begin
            t_valid = 1'b1; t_code = EXC_ECALL_U + {4'd0, csr.priv};
          end
          SYS_EBREAK: begin
            t_valid = 1'b1; t_code = EXC_BREAKPOINT; t_tval = h0.pc;
          end
          SYS_MRET: begin
            if (csr.priv != PRIV_M) begin t_valid = 1'b1; t_code = EXC_ILLEGAL; t_tval = {32'd0, h0.raw}; end
            else begin
              cvec[0] = 1'b1; mret = 1'b1; clear_resv = 1'b1;
              flush = 1'b1; fe_redirect = '{valid: 1'b1, pc: x_pc};
            end
          end
          SYS_SRET: begin
            if (csr.priv == PRIV_U || (csr.priv == PRIV_S && csr.tsr)) begin
              t_valid = 1'b1; t_code = EXC_ILLEGAL; t_tval = {32'd0, h0.raw};
            end else begin
              cvec[0] = 1'b1; sret = 1'b1; clear_resv = 1'b1;
              flush = 1'b1; fe_redirect = '{valid: 1'b1, pc: x_pc};
            end
          end
          SYS_WFI: begin
            if (csr.priv == PRIV_U || (csr.priv == PRIV_S && csr.tw)) begin
              t_valid = 1'b1; t_code = EXC_ILLEGAL; t_tval = {32'd0, h0.raw};
            end else if (irq_pend_local || wfi_cnt == 17'(WFI_TIMEOUT)) cvec[0] = 1'b1;
          end
          SYS_FENCE: begin
            if (stq_empty) cvec[0] = 1'b1;
          end
          SYS_FENCEI: begin
            if (sy_st == SY_DONE) begin
              cvec[0] = 1'b1; ic_flush = 1'b1;
              flush = 1'b1; fe_redirect = '{valid: 1'b1, pc: h0.pc + 64'd4};
            end else if (sy_st == SY_DFLUSH || stq_empty) begin
              dc_flush_req = 1'b1;
            end
          end
          SYS_SFENCE: begin
            if (csr.priv == PRIV_U || (csr.priv == PRIV_S && csr.tvm)) begin
              t_valid = 1'b1; t_code = EXC_ILLEGAL; t_tval = {32'd0, h0.raw};
            end else if (stq_empty) begin
              cvec[0] = 1'b1; tlb_flush = 1'b1;
              flush = 1'b1; fe_redirect = '{valid: 1'b1, pc: h0.pc + 64'd4};
            end
          end
          default: begin
            t_valid = 1'b1; t_code = EXC_ILLEGAL; t_tval = {32'd0, h0.raw};
          end
        endcase
      end else if (hd[0].done && hd[0].exc) begin
        t_valid = 1'b1; t_code = hd[0].cause; t_tval = hd[0].tval;
      end else begin
        // normal in-order retirement of up to COMMIT_W instructions
        stop = 1'b0;
        cf_seen = 1'b0;
        for (int i = 0; i < COMMIT_W; i++) begin
          if (!stop && hd_valid[i] && hd[i].done && !hd[i].exc && hd[i].uop.fu != FU_SYS &&
              !(cf_seen && hd[i].uop.cf != CF_NONE) && !(hd[i].uop.cf != CF_NONE && !bp_ready)) begin
            cvec[i] = 1'b1;
            if (hd[i].uop.cf != CF_NONE) cf_seen = 1'b1;
            if (hd[i].mispred) begin flush = 1'b1; stop = 1'b1; end
          end else begin
            stop = 1'b1;
          end
        end
      end
    end

    if (t_valid) begin
      flush = 1'b1; fe_redirect = '{valid: 1'b1, pc: t_pc}; clear_resv = 1'b1;
      for (int i = 0; i < COMMIT_W; i++) cvec[i] = 1'b0;
    end
  end

  // retirement bookkeeping
  always_comb begin
    int n, ns;
    n = 0; ns = 0;
    fflags_acc = '0; fs_dirty = 1'b0;
    bp_commit = '0;
    for (int i = 0; i < COMMIT_W; i++) begin
      rob_uop_t u;
      u = hd[i].uop;
      cm[i] = '{valid: cvec[i], rd_en: u.rd_en, rd_fp: u.rd_fp, rd: u.rd, pdst: u.pdst, old_pdst: u.old_pdst};
      if (cvec[i]) begin
        n++;
        if (u.fu == FU_MEM && u.op == MEM_STORE) ns++;
        fflags_acc |= hd[i].fflags;
        if (u.rd_en && u.rd_fp) fs_dirty = 1'b1;
        if (u.cf != CF_NONE)
          bp_commit = '{valid: 1'b1, pc: u.pc, cf: u.cf, btype: bp_type(u.cf, u.op), taken: hd[i].taken,
                        target: hd[i].target, rvc: u.rvc};
      end
    end
    commit_cnt = COMMIT_CW'(n);
    st_commit  = COMMIT_CW'(ns);
  end

  // SYS writeback (CSR read value)
  assign wbb[WB_SYS].valid   = sys_wb && !t_valid;
  assign wbb[WB_SYS].pdst    = hd[0].uop.pdst;
  assign wbb[WB_SYS].wen     = 1'b1;
  assign wbb[WB_SYS].data    = c_rdata;
  assign wbb[WB_SYS].rob_idx = rob_head;
  assign wk_valid[WB_SYS] = wbb[WB_SYS].valid;
  assign wk_tag[WB_SYS]   = wbb[WB_SYS].pdst;

  assign wfi_wait = hd_valid[0] && hd[0].uop.fu == FU_SYS && hd[0].uop.op == SYS_WFI && !hd[0].uop.exc && !cvec[0];
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) wfi_cnt <= '0;
    else if (hd_valid[0] && hd[0].uop.fu == FU_SYS && hd[0].uop.op == SYS_WFI && !cvec[0] && !flush) wfi_cnt <= wfi_cnt + 1'b1;
    else wfi_cnt <= '0;
  end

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

  // ======================================================================
  // Performance counters
  // ======================================================================
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) perf <= '0;
    else begin
      perf_t p;
      p = perf;
      p.cycles  += 1;
      p.instret += 64'(commit_cnt);
      for (int i = 0; i < COMMIT_W; i++) begin
        if (cvec[i] && hd[i].uop.cf == CF_BR) begin
          p.cond_br += 1;
          if (hd[i].mispred) p.cond_misp += 1;
        end
        if (cvec[i] && (hd[i].uop.cf == CF_JALR || hd[i].uop.cf == CF_RET ||
                        (hd[i].uop.cf == CF_CALL && hd[i].uop.op == BR_JALR))) begin
          p.jalr += 1;
          if (hd[i].mispred) p.jalr_misp += 1;
        end
      end
      if (dec_redirect.valid) p.dec_redirect += 1;
      perf <= p;
    end
  end

`ifdef KZ_DEBUG
  logic [15:0] stall_cnt;
  always_ff @(posedge clk) begin
    if (commit_cnt != 0 || t_valid) stall_cnt <= '0; else stall_cnt <= stall_cnt + 1;
    for (int i = 0; i < COMMIT_W; i++)
      if (cvec[i] && hd[i].mispred && hd[i].uop.op == BR_JALR && hd[i].uop.fu == FU_BRU)
        $display("JMISP pc=%h cf=%0d actual=%h", hd[i].uop.pc, hd[i].uop.cf, hd[i].target);
    if (stall_cnt == 16'd2000)
      $display("COMMIT STALL: head pc=%h fu=%0d op=%0d done=%b rob_cnt=%0d stq_empty=%b sy=%0d",
               hd[0].uop.pc, hd[0].uop.fu, hd[0].uop.op, hd[0].done, rob_count, stq_empty, sy_st);
  end
`endif

`ifdef KZ_TRACE
  import "DPI-C" function void kz_stat(input int id, input int n);
  always_ff @(posedge clk) if (rst_n) begin
    for (int i = 0; i < COMMIT_W; i++)
      if (cvec[i] && hd[i].uop.cf == CF_RET) begin
        kz_stat(ST_RET, 1);
        if (hd[i].mispred) kz_stat(ST_RET_MISP, 1);
      end
    if (commit_cnt == 0 && !t_valid) begin
      kz_stat(ST_ROB_STALL, 1);
      if (hd_valid[0] && hd[0].done && !hd[0].exc && hd[0].uop.cf != CF_NONE && !bp_ready) kz_stat(ST_BP_UQFULL, 1);
      if (hd_valid[0] && !hd[0].done && hd[0].uop.fu == FU_MEM) kz_stat(ST_ROB_MEM, 1);
    end
  end

  // ---- top-down commit-slot accounting ----
  logic td_bs_pend;      // a mispredict was resolved; decode waits for its flush
  logic td_recov;        // refilling after a flush
  logic td_recov_mis;    // ... which was a mispredict flush
  logic td_misp;         // a mispredicted branch commits (and flushes) this cycle
  always_comb begin
    td_misp = 1'b0;
    for (int i = 0; i < COMMIT_W; i++) if (cvec[i] && hd[i].mispred) td_misp = 1'b1;
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin td_bs_pend <= 1'b0; td_recov <= 1'b0; td_recov_mis <= 1'b0; end
    else begin
      if (flush) begin
        td_bs_pend <= 1'b0; td_recov <= 1'b1; td_recov_mis <= td_misp && !t_valid;
      end else begin
        if (bk_redirect.valid) td_bs_pend <= 1'b1;
        if (rob_count != 0) td_recov <= 1'b0;
      end
    end
  end
  always_ff @(posedge clk) if (rst_n) begin
    int n, lost, c;
    n = int'(commit_cnt);
    lost = COMMIT_W - n;
    kz_stat(TD_RETIRE, n);
    begin
      int d;
      d = 0;
      for (int i = 0; i < DEC_W; i++) if (ds_valid[i]) d++;
      if (d != 0) kz_stat(TD_DISPATCH, d);
    end
    if (hd_valid[0] && hd[0].uop.fu == FU_SYS && hd[0].uop.op == SYS_WFI && n == 0 && !t_valid) begin
      kz_stat(TD_IDLE, 1);     // idle cycles are reported separately
      lost = 0;
    end
    if (lost > 0) begin
      if (t_valid) c = TD_TRAP;
      else if (flush && td_misp) c = TD_BS_MISP;          // slots after a committed mispredict
      else if (flush) c = TD_SERIAL;                       // CSR write / xRET / fence.i / sfence
      else if (!hd_valid[n]) begin
        if (td_recov) c = td_recov_mis ? TD_BS_MISP : TD_BS_FLUSH;
        else if (td_bs_pend) c = TD_BS_MISP;
        else if (fe_ic_stall) c = TD_FE_ICACHE;
        else if (fe_itlb_stall) c = TD_FE_ITLB;
        else c = TD_FE_OTHER;
      end else begin
        rob_entry_t e;
        logic [ROB_W-1:0] ri;
        e = hd[n];
        ri = rob_head + ROB_W'(n);
        if (e.uop.fu == FU_SYS) c = TD_SERIAL;
        else if (e.done) c = e.exc ? TD_TRAP : (e.uop.cf != CF_NONE ? TD_CFLIMIT : TD_SERIAL);
        else unique case (e.uop.fu)
          FU_MEM:  c = lsu_miss_rob[ri] ? TD_MEM_MISS : lsu_tlb_rob[ri] ? TD_MEM_TLB :
                       lsu_opnd_rob[ri] ? TD_MEM_OPND : lsu_queue_rob[ri] ? TD_MEM_QUEUE : TD_MEM_OTHER;
          FU_DIV:  c = TD_DIV;
          FU_FPU:  c = TD_FPU;
          FU_MUL:  c = TD_MUL;
          default: c = TD_CORE;
        endcase
      end
      kz_stat(c, lost);
    end
  end
  import "DPI-C" function void kz_trace_commit(input int hart, input longint pc, input int insn, input int rvc,
                                               input int rd_en, input int rd_fp, input int rd,
                                               input longint wdata, input int priv_lvl);
  import "DPI-C" function void kz_trace_trap(input int hart, input longint epc, input int cause, input int irq,
                                             input longint tval);
  always_ff @(posedge clk) begin
    if (rst_n) begin
      for (int i = 0; i < COMMIT_W; i++) begin
        if (cvec[i]) begin
          logic [63:0] v;
          v = (i == 0 && sys_wb) ? c_rdata : prf[hd[i].uop.pdst];
          if (hd[i].uop.pdst == '0) v = '0;
          kz_trace_commit(int'(hartid), hd[i].uop.pc, hd[i].uop.raw, int'(hd[i].uop.rvc), int'(hd[i].uop.rd_en),
                          int'(hd[i].uop.rd_fp), int'(hd[i].uop.rd), v, int'(csr.priv));
        end
      end
      if (t_valid) kz_trace_trap(int'(hartid), t_epc, int'(t_code), int'(t_irq), t_tval);
    end
  end
`endif
endmodule
