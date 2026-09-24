// ============================================================================
// Load/store unit
//   memQ (in-order issue FIFO) -> R (operand read, in core) -> A -> M -> WB
//   A : address generation, misalignment, DTLB/PTW, permission checks;
//       stores are written to the STQ and complete here
//   M : D-cache access with byte-granular store-to-load forwarding,
//       uncached IO loads, LR/SC/AMO (executed non-speculatively at ROB head
//       with an empty store queue)
//   LMQ: a plain load that misses the D$ leaves M and parks here together
//       with its store-forwarding snapshot and the MSHR fetching its line;
//       it picks its dword from the D$ fill bus and writes back later, so
//       younger loads keep hitting (hit-under-miss) and missing
//       (miss-under-miss) behind it.  Disabled by mem_cfg.nb_off.
//   STQ: in-order FIFO; committed stores drain to D-cache or IO bus
// ============================================================================
module kz_lsu
  import kz_pkg::*;
(
  input  logic               clk,
  input  logic               rst_n,
  input  mem_cfg_t           mem_cfg,
  input  logic               flush,
  input  logic [ROB_W-1:0]   rob_head,
  // dispatch
  input  logic               enq_valid [DEC_W],
  input  uop_t               enq_uop   [DEC_W],
  input  logic [2:0]         enq_rdy   [DEC_W],
  output logic [MEMQ_W:0]    memq_free,
  // wakeup
  input  logic [NUM_WAKE-1:0] wk_valid,
  input  logic [PREG_W-1:0]  wk_tag [NUM_WAKE],
  // issue -> R stage (core reads operands)
  output logic               r_valid,
  output uop_t               r_uop,
  input  logic [63:0]        r_rs1,
  input  logic [63:0]        r_rs2,
  // CSR state
  input  csr_state_t         csr,
  input  logic               tlb_flush,
  // PTW
  output ptw_req_t           ptw_req,
  input  ptw_rsp_t           ptw_rsp,
  // D-cache
  output logic               dc_ld_req,
  output logic [55:0]        dc_ld_addr,
  input  logic               dc_ld_hit,
  input  logic [63:0]        dc_ld_data,
  input  logic               dc_ld_mshr_v,
  input  logic [$clog2(DC_MSHR)-1:0] dc_ld_mshr,
  input  logic               dc_ld_mshr_new,
  input  logic               dc_ld_mshr_pf,
  input  logic               dc_fill_v,
  input  logic [$clog2(DC_MSHR)-1:0] dc_fill_id,
  input  logic [511:0]       dc_fill_data,
  output logic               dc_pf_req,
  output logic [49:0]        dc_pf_line,
  input  logic               dc_pf_gnt,
  output dc_st_req_t         dc_st,
  input  logic               dc_st_done,
  // IO bus
  output io_req_t            io_req,
  input  io_rsp_t            io_rsp,
  // results
  output wb_t                wb,
  output cmpl_t              cmpl_a,
  output cmpl_t              cmpl_m,
  // commit
  input  logic [COMMIT_CW-1:0] st_commit,     // number of stores committed this cycle
  input  logic               clear_resv,      // trap / xRET
  output logic               stq_empty,
  output logic               head_locked,     // un-interruptible op in flight
  // statistics: ROB entries currently waiting for a D$ miss / a DTLB walk
  output logic [ROB_SIZE-1:0] stat_miss_rob,
  output logic [ROB_SIZE-1:0] stat_tlb_rob,
  output logic [ROB_SIZE-1:0] stat_opnd_rob,    // in memQ, operands not ready
  output logic [ROB_SIZE-1:0] stat_queue_rob,   // in memQ, ready, waiting for older ops
  // debug: store drain monitor (tohost)
  output logic               dbg_st_valid,
  output logic [55:0]        dbg_st_addr,
  output logic [63:0]        dbg_st_data
);
  // ------------------------------------------------------------------ memQ
  uop_t        q_u   [MEMQ_SIZE];
  logic [2:0]  q_rdy [MEMQ_SIZE];
  logic [MEMQ_W-1:0] q_head, q_tail;
  logic [MEMQ_W:0]   q_cnt;
  assign memq_free = (MEMQ_W+1)'(MEMQ_SIZE) - q_cnt;

  function automatic logic woken(input logic [PREG_W-1:0] p, input logic [NUM_WAKE-1:0] vv,
                                 input logic [PREG_W-1:0] t [NUM_WAKE]);
    logic r;
    r = 1'b0;
    for (int i = 0; i < NUM_WAKE; i++) if (vv[i] && t[i] == p) r = 1'b1;
    return r;
  endfunction

  // ------------------------------------------------------------------ STQ
  logic [52:0] s_addr  [STQ_SIZE];   // dword address (paddr[55:3])
  logic [63:0] s_data  [STQ_SIZE];
  logic [7:0]  s_mask  [STQ_SIZE];
  logic        s_io    [STQ_SIZE];
  logic [STQ_W-1:0] s_head, s_cmt, s_tail;   // head <= cmt <= tail
  logic [STQ_W:0]   s_cnt, s_ccnt;           // total, committed-not-drained
  // stq_empty: every committed (i.e. older-than-head) store has drained.
  // Younger, uncommitted stores may still be present.
  assign stq_empty = (s_ccnt == 0);

  // ------------------------------------------------------------------ pipeline regs
  logic        rv;          // R stage
  uop_t        ru;
  logic        av;          // A stage
  uop_t        au;
  logic [63:0] a_rs1, a_rs2;
  logic        mv;          // M stage
  uop_t        mu;
  logic [55:0] m_pa;
  logic        m_io;
  logic [63:0] m_wdata;     // aligned store data for SC/AMO (rs2)
  logic        m_io_sent;

  logic        resv_v;
  logic [55:0] resv_a;

  // ------------------------------------------------------------------ LMQ (parked load misses)
  localparam int LQ  = DC_LMQ;
  localparam int LQW = $clog2(LQ);
  localparam int DMW = $clog2(DC_MSHR);
  logic            l_v   [LQ];
  logic            l_hd  [LQ];     // data captured from the fill bus
  uop_t            l_u   [LQ];
  logic [5:0]      l_off [LQ];
  logic [63:0]     l_fd  [LQ];     // store-forwarding snapshot
  logic [7:0]      l_fm  [LQ];
  logic [DMW-1:0]  l_m   [LQ];
  logic [63:0]     l_d   [LQ];
  // Write-back choice: an entry that already holds its data, else an entry
  // whose line is on the fill bus this cycle (written back straight from it).
  logic            l_free_v, l_wb_v, l_hdv, l_fbv;
  logic [LQW-1:0]  l_free_i, l_wb_i, l_hdi, l_fbi;
  always_comb begin
    l_free_v = 1'b0; l_free_i = '0; l_hdv = 1'b0; l_hdi = '0; l_fbv = 1'b0; l_fbi = '0;
    for (int i = LQ - 1; i >= 0; i--) begin
      if (!l_v[i]) begin l_free_v = 1'b1; l_free_i = LQW'(i); end
      if (l_v[i] && l_hd[i]) begin l_hdv = 1'b1; l_hdi = LQW'(i); end
      if (l_v[i] && !l_hd[i] && dc_fill_v && l_m[i] == dc_fill_id) begin l_fbv = 1'b1; l_fbi = LQW'(i); end
    end
    l_wb_v = l_hdv || l_fbv;
    l_wb_i = l_hdv ? l_hdi : l_fbi;
  end
  logic [63:0] l_res;
  always_comb begin
    logic [63:0] raw, dw;
    dw = l_hdv ? l_d[l_wb_i] : dc_fill_data[l_off[l_wb_i][5:3]*64 +: 64];
    for (int b = 0; b < 8; b++) raw[b*8 +: 8] = l_fm[l_wb_i][b] ? l_fd[l_wb_i][b*8 +: 8] : dw[b*8 +: 8];
    l_res = fmt_load(raw, l_off[l_wb_i][2:0], l_u[l_wb_i].msize, l_u[l_wb_i].munsigned, l_u[l_wb_i].rd_fp);
  end

  // D-TLB fault latch
  logic        pf_v;
  logic [26:0] pf_vpn;
  logic        pf_is_pf;

  assign r_valid = rv;
  assign r_uop   = ru;

  // ------------------------------------------------------------------ A stage (comb)
  logic [63:0] va;
  logic [1:0]  eff_priv;
  logic        xlat;
  logic        is_ld, is_st, is_amo_like;
  logic        tlb_hit;
  logic [43:0] tlb_ppn;
  logic [7:0]  tlb_perm;
  logic [55:0] a_pa;
  logic        a_misal, a_pf, a_af, a_need_ptw;
  logic        a_io;
  logic        a_stall, a_go;
  logic [7:0]  a_mask;
  logic [63:0] a_sdata;

  assign va = a_rs1 + au.imm;
  assign eff_priv = (csr.priv == PRIV_M && csr.mprv) ? csr.mpp : csr.priv;
  assign xlat = csr.sv39 && (eff_priv != PRIV_M);
  assign is_ld = (au.op == MEM_LOAD) || (au.op == MEM_LR);
  assign is_st = !is_ld;          // store, SC, AMO
  assign is_amo_like = (au.op == MEM_LR) || (au.op == MEM_SC) || (au.op == MEM_AMO);

  kz_tlb #(.ENTRIES(16)) u_dtlb (
    .clk, .rst_n, .flush(tlb_flush),
    .l_vpn(va[38:12]), .l_hit(tlb_hit), .l_ppn(tlb_ppn), .l_perm(tlb_perm),
    .l2_vpn('0), .l2_hit(), .l2_ppn(), .l2_perm(),
    .f_valid(ptw_rsp.valid && ptw_rsp.is_d && !ptw_rsp.pf && !ptw_rsp.af), .f(ptw_rsp)
  );

  always_comb begin
    logic [2:0] szm;
    unique case (au.msize)
      2'd0: szm = 3'b000;
      2'd1: szm = 3'b001;
      2'd2: szm = 3'b011;
      default: szm = 3'b111;
    endcase
    a_misal = (va[2:0] & szm) != 3'b000;
    a_pf = 1'b0; a_need_ptw = 1'b0;
    a_pa = va[55:0];
    if (!a_misal && xlat) begin
      a_pa = {tlb_ppn, va[11:0]};
      if (va[63:39] != {25{va[38]}}) a_pf = 1'b1;
      else if (!tlb_hit) begin
        if (pf_v && pf_vpn == va[38:12]) a_pf = pf_is_pf;
        else a_need_ptw = 1'b1;
      end else begin
        // perm = {D,A,G,U,X,W,R,V}
        if (!tlb_perm[6]) a_pf = 1'b1;
        if (is_ld && !(tlb_perm[1] || (csr.mxr && tlb_perm[3]))) a_pf = 1'b1;
        if (is_st && !(tlb_perm[2] && tlb_perm[7])) a_pf = 1'b1;
        if (au.op == MEM_AMO && !tlb_perm[1]) a_pf = 1'b1;
        if (eff_priv == PRIV_U && !tlb_perm[4]) a_pf = 1'b1;
        if (eff_priv == PRIV_S && tlb_perm[4] && !csr.sum) a_pf = 1'b1;
      end
    end
    a_io = is_io({8'd0, a_pa});
    a_af = !a_misal && !a_pf && !a_need_ptw &&
           ((xlat && !tlb_hit && pf_v && pf_vpn == va[38:12] && !pf_is_pf) ||
            !(is_dram({8'd0, a_pa}) || a_io || (is_ld && is_brom({8'd0, a_pa}))) || (a_io && is_amo_like));
    // store data / mask aligned into the dword
    unique case (au.msize)
      2'd0: a_mask = 8'b0000_0001 << va[2:0];
      2'd1: a_mask = 8'b0000_0011 << va[2:0];
      2'd2: a_mask = 8'b0000_1111 << va[2:0];
      default: a_mask = 8'b1111_1111;
    endcase
    a_sdata = a_rs2 << {va[2:0], 3'b000};
  end

  logic a_exc;
  logic [5:0] a_cause;
  always_comb begin
    a_exc = a_misal || a_pf || a_af;
    if (a_misal)   a_cause = is_ld ? EXC_LADDR_MISALIGN : EXC_SADDR_MISALIGN;
    else if (a_pf) a_cause = is_ld ? EXC_LPAGE : EXC_SPAGE;
    else           a_cause = is_ld ? EXC_LACCESS : EXC_SACCESS;
  end

  // stall conditions in A
  logic m_stall;
  logic at_head;
  assign at_head = (au.rob_idx == rob_head);
  always_comb begin
    a_stall = 1'b0;
    if (av && !a_exc) begin
      if (a_need_ptw) a_stall = 1'b1;
      // a store must not enter the STQ while an older load is still in M
      // (the load's forwarding scan must only see older stores)
      else if (au.op == MEM_STORE) a_stall = (s_cnt == STQ_SIZE) || (mv && m_stall);
      else begin
        // loads: need M stage free; IO loads and atomics must be oldest with empty STQ
        if (mv && m_stall) a_stall = 1'b1;
        if ((a_io || is_amo_like) && !(at_head && stq_empty)) a_stall = 1'b1;
      end
    end
  end
  assign a_go = av && !a_stall;

  assign ptw_req.valid = av && a_need_ptw && !flush;

  always_comb begin
    stat_miss_rob = '0;
    stat_tlb_rob  = '0;
    for (int i = 0; i < LQ; i++) if (l_v[i]) stat_miss_rob[l_u[i].rob_idx] = 1'b1;
    if (mv && !m_io && m_stall && dc_ld_req && !dc_ld_hit) stat_miss_rob[mu.rob_idx] = 1'b1;
    if (av && a_need_ptw) stat_tlb_rob[au.rob_idx] = 1'b1;
    stat_opnd_rob  = '0;
    stat_queue_rob = '0;
    for (int k = 0; k < MEMQ_SIZE; k++) begin
      logic [MEMQ_W-1:0] e;
      e = q_head + MEMQ_W'(k);
      if (k < int'(q_cnt)) begin
        if (&q_rdy[e]) stat_queue_rob[q_u[e].rob_idx] = 1'b1;
        else           stat_opnd_rob[q_u[e].rob_idx]  = 1'b1;
      end
    end
  end

  // ------------------------------------------------------------------ stride prefetcher
  kz_dpf u_dpf (
    .clk, .rst_n, .en(!mem_cfg.pf_off), .pdist(mem_cfg.pf_dist),
    .t_valid(av && a_go && !a_exc && !a_io && (au.op == MEM_LOAD || au.op == MEM_STORE) && !flush),
    .t_pc(au.pc), .t_pa(a_pa),
    .pf_req(dc_pf_req), .pf_line(dc_pf_line), .pf_gnt(dc_pf_gnt)
  );
  assign ptw_req.vpn   = va[38:12];

  // ------------------------------------------------------------------ M stage (comb)
  logic [63:0] fwd_data;
  logic [7:0]  fwd_mask;
  logic [7:0]  m_bmask;
  always_comb begin
    unique case (mu.msize)
      2'd0: m_bmask = 8'b0000_0001 << m_pa[2:0];
      2'd1: m_bmask = 8'b0000_0011 << m_pa[2:0];
      2'd2: m_bmask = 8'b0000_1111 << m_pa[2:0];
      default: m_bmask = 8'b1111_1111;
    endcase
    fwd_data = '0; fwd_mask = '0;
    // walk from oldest to youngest so younger entries overwrite
    for (int k = 0; k < STQ_SIZE; k++) begin
      logic [STQ_W-1:0] e;
      e = s_head + STQ_W'(k);
      if (k < s_cnt && s_addr[e] == m_pa[55:3]) begin
        for (int b = 0; b < 8; b++) if (s_mask[e][b]) begin
          fwd_data[b*8 +: 8] = s_data[e][b*8 +: 8];
          fwd_mask[b] = 1'b1;
        end
      end
    end
  end

  logic        m_done;
  logic [63:0] m_raw;       // merged dword
  logic [63:0] m_res;
  logic        m_sc_ok;
  logic [63:0] amo_old, amo_new;

  logic m_full_fwd;
  assign m_full_fwd = &(fwd_mask | ~m_bmask);
  assign dc_ld_req  = mv && !m_io && (mu.op == MEM_AMO || mu.op == MEM_LR || (mu.op == MEM_LOAD && !m_full_fwd));
  assign dc_ld_addr = m_pa;

  // a parked load writing back takes the WB port; a plain load in M waits
  logic m_blocked;
  assign m_blocked = l_wb_v && !m_io && !is_amo_like_m(mu);
  logic m_park;         // plain load miss leaves M for the LMQ

  always_comb begin
    for (int b = 0; b < 8; b++)
      m_raw[b*8 +: 8] = fwd_mask[b] ? fwd_data[b*8 +: 8] : dc_ld_data[b*8 +: 8];
    if (m_io) m_raw = io_rsp.rdata;
  end

  function automatic logic [63:0] fmt_load(input logic [63:0] dw, input logic [2:0] off,
                                           input logic [1:0] sz, input logic uns, input logic fp);
    logic [63:0] s;
    s = dw >> {off, 3'b000};
    unique case (sz)
      2'd0: return uns ? {56'd0, s[7:0]}  : {{56{s[7]}},  s[7:0]};
      2'd1: return uns ? {48'd0, s[15:0]} : {{48{s[15]}}, s[15:0]};
      2'd2: return fp ? {32'hFFFF_FFFF, s[31:0]} : (uns ? {32'd0, s[31:0]} : {{32{s[31]}}, s[31:0]});
      default: return s;
    endcase
  endfunction

  always_comb begin
    logic [63:0] a, b;
    logic w;
    w = (mu.msize == 2'd2);
    amo_old = fmt_load(m_raw, m_pa[2:0], mu.msize, 1'b0, 1'b0);
    a = amo_old;
    b = w ? sext32(m_wdata[31:0]) : m_wdata;
    unique case (mu.amo_op)
      AMO_SWAP: amo_new = b;
      AMO_ADD:  amo_new = a + b;
      AMO_XOR:  amo_new = a ^ b;
      AMO_AND:  amo_new = a & b;
      AMO_OR:   amo_new = a | b;
      AMO_MIN:  amo_new = ($signed(a) < $signed(b)) ? a : b;
      AMO_MAX:  amo_new = ($signed(a) > $signed(b)) ? a : b;
      AMO_MINU: amo_new = (w ? (a[31:0] < b[31:0]) : (a < b)) ? a : b;
      AMO_MAXU: amo_new = (w ? (a[31:0] > b[31:0]) : (a > b)) ? a : b;
      default:  amo_new = b;
    endcase
  end

  assign m_sc_ok = resv_v && (resv_a == m_pa);

  // D-cache store port: SC / AMO from M, else STQ drain
  logic m_wr;    // M-stage wants to write
  assign m_wr = mv && !m_blocked && ((mu.op == MEM_AMO && dc_ld_hit) || (mu.op == MEM_SC && m_sc_ok));

  logic drain_v;
  logic [STQ_W-1:0] dh;
  assign dh = s_head;
  assign drain_v = (s_ccnt != 0);

  always_comb begin
    dc_st = '0;
    if (m_wr) begin
      dc_st.valid = 1'b1;
      dc_st.addr  = {m_pa[55:3], 3'b000};
      dc_st.data  = ((mu.op == MEM_AMO) ? amo_new : m_wdata) << {m_pa[2:0], 3'b000};
      dc_st.mask  = m_bmask;
    end else if (drain_v && !s_io[dh]) begin
      dc_st.valid = 1'b1;
      dc_st.addr  = {s_addr[dh], 3'b000};
      dc_st.data  = s_data[dh];
      dc_st.mask  = s_mask[dh];
    end
  end

  // IO bus
  always_comb begin
    io_req = '0;
    if (mv && m_io && !m_io_sent) begin
      io_req.valid = 1'b1; io_req.we = 1'b0; io_req.addr = {m_pa[55:3], 3'b000}; io_req.mask = m_bmask;
    end else if (!(mv && m_io) && drain_v && s_io[dh]) begin
      io_req.valid = 1'b1; io_req.we = 1'b1; io_req.addr = {s_addr[dh], 3'b000};
      io_req.wdata = s_data[dh]; io_req.mask = s_mask[dh];
    end
  end
  logic io_st_done;
  logic io_st_wait;
  assign io_st_done = io_st_wait && io_rsp.rvalid;

  // M completion
  always_comb begin
    m_done = 1'b0;
    m_res  = '0;
    if (mv) begin
      unique case (mu.op)
        MEM_LOAD, MEM_LR: begin
          if (m_io) m_done = m_io_sent && io_rsp.rvalid && !io_st_wait;
          else      m_done = dc_ld_hit || m_full_fwd;
          m_res = fmt_load(m_raw, m_pa[2:0], mu.msize, mu.munsigned, mu.rd_fp);
        end
        MEM_SC: begin
          m_done = m_sc_ok ? dc_st_done : 1'b1;
          m_res  = m_sc_ok ? 64'd0 : 64'd1;
        end
        MEM_AMO: begin
          m_done = dc_ld_hit && dc_st_done;
          m_res  = amo_old;
        end
        default: ;
      endcase
      if (m_blocked) m_done = 1'b0;
    end
  end
  assign m_park  =mv && !m_io && mu.op == MEM_LOAD && !m_done && !mem_cfg.nb_off &&
                   dc_ld_mshr_v && l_free_v && LQ > 0;
  assign m_stall = mv && !m_done && !m_park;
  assign head_locked = mv && (m_io || is_amo_like_m(mu));

  function automatic logic is_amo_like_m(input uop_t u);
    return (u.op == MEM_LR) || (u.op == MEM_SC) || (u.op == MEM_AMO);
  endfunction

  always_comb begin
    wb = '0;
    cmpl_m = '0;
    if (l_wb_v) begin
      wb.valid   = !flush;
      wb.pdst    = l_u[l_wb_i].pdst;
      wb.wen     = l_u[l_wb_i].rd_en;
      wb.data    = l_res;
      wb.rob_idx = l_u[l_wb_i].rob_idx;
    end else begin
      wb.valid   = mv && m_done && !flush;
      wb.pdst    = mu.pdst;
      wb.wen     = mu.rd_en;
      wb.data    = m_res;
      wb.rob_idx = mu.rob_idx;
    end
    cmpl_m.valid   = wb.valid;
    cmpl_m.rob_idx = wb.rob_idx;
  end
  always_comb begin
    cmpl_a = '0;
    cmpl_a.valid   = av && !flush && (a_exc || (au.op == MEM_STORE && a_go));
    cmpl_a.rob_idx = au.rob_idx;
    cmpl_a.exc     = a_exc;
    cmpl_a.cause   = a_cause;
    cmpl_a.tval    = va;
  end

  // memQ head issue
  logic q_issue;
  logic r_go;
  assign r_go = rv && (!av || a_go || (av && a_exc));
  // A stage accepts R when A is empty or advancing
  logic a_free;
  assign a_free = !av || a_go || a_exc;
  assign q_issue = (q_cnt != 0) && (&q_rdy[q_head]) && (!rv || a_free);

  // debug store monitor
  assign dbg_st_valid = (drain_v && !s_io[dh] && !m_wr && dc_st_done) || (drain_v && s_io[dh] && io_st_done);
  assign dbg_st_addr  = {s_addr[dh], 3'b000};
  assign dbg_st_data  = s_data[dh];

`ifdef KZ_DEBUG
  always_ff @(posedge clk) begin
    if (av && a_go && !a_exc && au.op == MEM_STORE && !flush)
      $display("%0t LSU ST  pc=%h va=%h pa=%h data=%h mask=%b rob=%0d", $time, au.pc, va, a_pa, a_sdata, a_mask, au.rob_idx);
    if (mv && m_done && !flush)
      $display("%0t LSU LD  pc=%h pa=%h hit=%b fwd=%b raw=%h res=%h stq_cnt=%0d", $time, mu.pc, m_pa, dc_ld_hit, fwd_mask, m_raw, m_res, s_cnt);
    if (dc_st.valid && dc_st_done)
      $display("%0t LSU DRN addr=%h data=%h mask=%b", $time, dc_st.addr, dc_st.data, dc_st.mask);
  end
`endif
  // ------------------------------------------------------------------ sequential
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < MEMQ_SIZE; i++) begin q_u[i] <= '0; q_rdy[i] <= '0; end
      q_head <= '0; q_tail <= '0; q_cnt <= '0;
      for (int i = 0; i < STQ_SIZE; i++) begin s_addr[i] <= '0; s_data[i] <= '0; s_mask[i] <= '0; s_io[i] <= 1'b0; end
      s_head <= '0; s_cmt <= '0; s_tail <= '0; s_cnt <= '0; s_ccnt <= '0;
      rv <= 1'b0; ru <= '0; av <= 1'b0; au <= '0; a_rs1 <= '0; a_rs2 <= '0;
      mv <= 1'b0; mu <= '0; m_pa <= '0; m_io <= 1'b0; m_wdata <= '0; m_io_sent <= 1'b0;
      resv_v <= 1'b0; resv_a <= '0;
      pf_v <= 1'b0; pf_vpn <= '0; pf_is_pf <= 1'b0;
      io_st_wait <= 1'b0;
      for (int i = 0; i < LQ; i++) begin l_v[i] <= 1'b0; l_hd[i] <= 1'b0; end
    end else begin
      // ---------------- LMQ ----------------
      for (int i = 0; i < LQ; i++)
        if (l_v[i] && !l_hd[i] && dc_fill_v && l_m[i] == dc_fill_id) begin
          l_hd[i] <= 1'b1;
          l_d[i]  <= dc_fill_data[l_off[i][5:3]*64 +: 64];
        end
      if (l_wb_v) l_v[l_wb_i] <= 1'b0;
      if (m_park && !flush) begin
        l_v[l_free_i]   <= 1'b1;
        l_hd[l_free_i]  <= 1'b0;
        l_u[l_free_i]   <= mu;
        l_off[l_free_i] <= m_pa[5:0];
        l_fd[l_free_i]  <= fwd_data;
        l_fm[l_free_i]  <= fwd_mask;
        l_m[l_free_i]   <= dc_ld_mshr;
      end
      if (flush) for (int i = 0; i < LQ; i++) l_v[i] <= 1'b0;

      // ---------------- PTW fault latch ----------------
      if (ptw_rsp.valid && ptw_rsp.is_d && (ptw_rsp.pf || ptw_rsp.af)) begin
        pf_v <= 1'b1; pf_vpn <= ptw_rsp.vpn; pf_is_pf <= ptw_rsp.pf;
      end
      if (tlb_flush || flush) pf_v <= 1'b0;

      // ---------------- STQ drain / commit ----------------
      begin
        logic [STQ_W:0] cnt, ccnt;
        logic [STQ_W-1:0] hd, cm, tl;
        cnt = s_cnt; ccnt = s_ccnt; hd = s_head; cm = s_cmt; tl = s_tail;
        // drain
        if ((drain_v && !s_io[dh] && !m_wr && dc_st_done) || io_st_done) begin
          hd = hd + 1'b1; cnt = cnt - 1'b1; ccnt = ccnt - 1'b1;
        end
        // commit
        cm = cm + STQ_W'(st_commit);
        ccnt = ccnt + (STQ_W+1)'(st_commit);
        // flush: drop uncommitted
        if (flush) begin
          tl = cm;
          cnt = ccnt;
        end else if (av && a_go && !a_exc && au.op == MEM_STORE) begin
          s_addr[tl] <= a_pa[55:3];
          s_data[tl] <= a_sdata;
          s_mask[tl] <= a_mask;
          s_io[tl]   <= a_io;
          tl = tl + 1'b1;
          cnt = cnt + 1'b1;
        end
        s_head <= hd; s_cmt <= cm; s_tail <= tl; s_cnt <= cnt; s_ccnt <= ccnt;
      end
      // IO store handshake
      if (io_req.valid && io_req.we && io_rsp.gnt) io_st_wait <= 1'b1;
      if (io_st_done) io_st_wait <= 1'b0;

      if (clear_resv) resv_v <= 1'b0;

      if (flush) begin
        q_head <= '0; q_tail <= '0; q_cnt <= '0;
        rv <= 1'b0; av <= 1'b0;
        // an in-flight IO load cannot be flushed (head_locked prevents it)
        mv <= 1'b0; m_io_sent <= 1'b0;
      end else begin
        // ---------------- memQ ----------------
        logic [MEMQ_W:0]   cnt;
        logic [MEMQ_W-1:0] tl;
        cnt = q_cnt; tl = q_tail;
        for (int i = 0; i < MEMQ_SIZE; i++) begin
          if (q_u[i].rs1_en && woken(q_u[i].prs1, wk_valid, wk_tag)) q_rdy[i][0] <= 1'b1;
          if (q_u[i].rs2_en && woken(q_u[i].prs2, wk_valid, wk_tag)) q_rdy[i][1] <= 1'b1;
        end
        if (q_issue) begin
          q_head <= q_head + 1'b1;
          cnt = cnt - 1'b1;
        end
        for (int k = 0; k < DEC_W; k++) begin
          if (enq_valid[k]) begin
            q_u[tl]   <= enq_uop[k];
            q_rdy[tl] <= {1'b1, enq_rdy[k][1:0]};
            tl = tl + 1'b1;
            cnt = cnt + 1'b1;
          end
        end
        q_tail <= tl; q_cnt <= cnt;

        // ---------------- R stage ----------------
        if (q_issue) begin
          rv <= 1'b1; ru <= q_u[q_head];
        end else if (r_go) begin
          rv <= 1'b0;
        end

        // ---------------- A stage ----------------
        if (r_go) begin
          av <= 1'b1; au <= ru; a_rs1 <= r_rs1; a_rs2 <= r_rs2;
        end else if (av && (a_go || a_exc)) begin
          av <= 1'b0;
        end

        // ---------------- M stage ----------------
        if (av && a_go && !a_exc && au.op != MEM_STORE) begin
          mv <= 1'b1; mu <= au; m_pa <= a_pa; m_io <= a_io; m_wdata <= a_rs2; m_io_sent <= 1'b0;
        end else if (mv && (m_done || m_park)) begin
          mv <= 1'b0;
        end
        if (mv && m_io && io_req.valid && !io_req.we && io_rsp.gnt) m_io_sent <= 1'b1;

        // reservation
        if (mv && m_done) begin
          if (mu.op == MEM_LR) begin resv_v <= 1'b1; resv_a <= m_pa; end
          if (mu.op == MEM_SC) resv_v <= 1'b0;
        end
      end
    end
  end
`ifdef KZ_TRACE
  import "DPI-C" function void kz_stat(input int id, input int n);
  logic m_counted;     // miss of the load in M already counted
  always_ff @(posedge clk) begin
    if (!rst_n || flush || (av && a_go && !a_exc && au.op != MEM_STORE)) m_counted <= 1'b0;
    else if (dc_ld_req && dc_ld_mshr_v) m_counted <= 1'b1;
  end
  always_ff @(posedge clk) if (rst_n && !flush) begin
    if (av && a_go && !a_exc && au.op == MEM_LOAD && !a_io) kz_stat(ST_DC_LD, 1);
    if (mv && !m_io && m_stall) kz_stat(ST_LSU_MSTALL, 1);
    if (dc_ld_req && dc_ld_mshr_v && !m_counted) begin
      kz_stat(dc_ld_mshr_new ? ST_DC_LD_MISS : ST_DC_LD_MERGE, 1);
      if (dc_ld_mshr_pf) kz_stat(ST_PF_LATE, 1);
    end
    if (dc_ld_req && !dc_ld_hit && !dc_ld_mshr_v) kz_stat(ST_DC_MSHR_FULL, 1);
    if (mv && mu.op == MEM_LOAD && dc_ld_mshr_v && !l_free_v && !mem_cfg.nb_off) kz_stat(ST_LMQ_FULL, 1);
  end
`endif
endmodule
