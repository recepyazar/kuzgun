// ============================================================================
// Decode stage: DEC_W-wide decode + authoritative branch prediction
//   * RVC expansion, full RV64GC decode
//   * TAGE-SC-L direction prediction, RAS for returns, direct targets
//     computed here, BTB target reused for indirect jumps
//   * at most one control-flow instruction per cycle (single predictor port)
//   * the predictor arrays are SRAMs: one cycle ahead, decode names the
//     control-flow instruction it will look up next (from the fetch queue and
//     the entries entering it), so its words are ready when it gets here
//   * redirects fetch when its prediction differs from the BTB-steered path
// Output: a DEC_W-slot pipeline register towards rename.
// ============================================================================
module kz_decode
  import kz_pkg::*;
(
  input  logic              clk,
  input  logic              rst_n,
  input  logic              bp_1rd,         // predictor arrays: one shared read port
  input  logic              bp_static,      // run time: static prediction (BTFN), no ITTAGE
  // fetch queue
  input  logic              fq_valid [FQ_WIN],   // [DEC_W..] only to look one group ahead
  input  fetch_entry_t      fq       [FQ_WIN],
  output logic [DEC_CW-1:0] fq_deq,
  // CSR state
  input  logic              fs_off,
  input  ext_en_t           ext_en,         // enabled extensions (build and misa)
  // control
  input  logic              flush,          // commit flush (any)
  input  logic              bk_redirect,    // early mispredict redirect from execute
  output redirect_t         dec_redirect,
  // BTB training from decode
  output btb_upd_t          btb_upd,
  // commit-side predictor training
  input  bp_commit_t        bp_commit,
  output logic              bp_ready,       // a control-flow instruction may commit
  input  logic              fq_in_v [FETCH_SLOTS],   // entries entering the fetch queue now
  input  fetch_entry_t      fq_in   [FETCH_SLOTS],
  // to rename
  output logic              dr_valid [DEC_W],
  output uop_t              dr_uop   [DEC_W],
  input  logic [DEC_CW-1:0] rn_accept,      // number of dr slots consumed this cycle
  // stats
  output logic [2:0]        pred_src
);
  // ---------------------------------------------------------------- decoders
  uop_t        du    [DEC_W];
  logic [31:0] ex    [DEC_W];
  logic        exill [DEC_W];
  logic        isrvc [DEC_W];
  for (genvar i = 0; i < DEC_W; i++) begin : g_dec
    assign isrvc[i] = (fq[i].raw[1:0] != 2'b11);
    kz_rvc_expand u_rvc (.ci(fq[i].raw[15:0]), .instr(ex[i]), .illegal(exill[i]));
    kz_decoder u_dec (
      .pc(fq[i].pc),
      .instr(isrvc[i] ? ex[i] : fq[i].raw),
      .raw(isrvc[i] ? {16'd0, fq[i].raw[15:0]} : fq[i].raw),
      .rvc(isrvc[i]),
      .rvc_illegal(isrvc[i] && exill[i]),
      .fetch_exc(fq[i].exc), .fetch_cause(fq[i].cause), .fetch_tval(fq[i].tval),
      .fs_off(fs_off), .ext_en(ext_en),
      .uop(du[i])
    );
  end

  // ---------------------------------------------------------------- RAS
  // (RAS_N = 0: no RAS, returns use the BTB target like other indirect
  // jumps; the arrays below are then a never-used dummy entry)
  localparam int RAS_A = (RAS_N > 0) ? RAS_N : 1;
  localparam int RAS_W = (RAS_N > 1) ? $clog2(RAS_N) : 1;
  logic [63:0] ras_s [RAS_A];
  logic [63:0] ras_c [RAS_A];
  logic [RAS_W-1:0] ras_sp, ras_cp;     // points to next free slot
  logic        flush_d;

  // ---------------------------------------------------------------- predictor
  logic        p_taken;
  logic        pr_ready, p_ok, it_ok, c_ready_t, c_ready_i;
  logic        r_valid, r_dir, r_ind;   // predictor array read for the next cycle
  logic [63:0] r_pc;
  logic [63:0] p_pc;
  logic        s_valid, s_cond, s_taken;
  logic [1:0]  s_type;
  logic [63:0] s_target;

  // direction predictor (BP_DIR): 0 TAGE-SC-L, 1 bimodal, 2 static (no logic)
  if (BP_DIR == 0) begin : g_tage
    kz_tage_sc_l #(.NT(TAGE_NT), .LOGT(TAGE_LOGT), .LOGB(TAGE_LOGB)) u_bp (
      .clk, .rst_n, .shared_rd(bp_1rd),
      .r_valid(r_valid && r_dir), .r_pc,
      .p_pc(p_pc), .p_ok(p_ok), .p_taken(p_taken), .p_src(pred_src),
      .s_valid(s_valid), .s_pc(p_pc), .s_type(s_type), .s_taken(s_taken), .s_target(s_target),
      .c_valid(bp_commit.valid), .c_pc(bp_commit.pc), .c_type(bp_commit.btype), .c_taken(bp_commit.taken),
      .c_target(bp_commit.target), .c_ready(c_ready_t),
      .flush(flush), .ready(pr_ready)
    );
  end else if (BP_DIR == 1) begin : g_bim
    kz_bimodal #(.LOGB(BIM_LOGB)) u_bp (
      .clk, .rst_n, .shared_rd(bp_1rd),
      .r_valid(r_valid && r_dir), .r_pc,
      .p_pc(p_pc), .p_ok(p_ok), .p_taken(p_taken), .p_src(pred_src),
      .s_valid(s_valid), .s_pc(p_pc), .s_type(s_type), .s_taken(s_taken), .s_target(s_target),
      .c_valid(bp_commit.valid), .c_pc(bp_commit.pc), .c_type(bp_commit.btype), .c_taken(bp_commit.taken),
      .c_target(bp_commit.target), .c_ready(c_ready_t),
      .flush(flush), .ready(pr_ready)
    );
  end else begin : g_static
    assign p_ok = 1'b1; assign p_taken = 1'b0; assign pred_src = 3'd0;
    assign c_ready_t = 1'b1; assign pr_ready = 1'b1;
  end

  // ---------------------------------------------------------------- indirect target predictor
  logic        it_hit;
  logic [63:0] it_target;
  logic        it_hit_a;
  if (HAS_ITTAGE) begin : g_itt
    kz_ittage u_itp (
      .clk, .rst_n, .shared_rd(bp_1rd),
      .r_valid(r_valid && r_ind), .r_pc,
      .p_pc(p_pc), .p_ok(it_ok), .p_hit(it_hit_a), .p_target(it_target),
      .s_valid(s_valid), .s_pc(p_pc), .s_taken(s_taken), .s_target(s_target),
      .c_valid(bp_commit.valid), .c_train(bp_commit.btype == 2'd2 && bp_commit.cf != CF_RET),
      .c_pc(bp_commit.pc), .c_taken(bp_commit.taken), .c_target(bp_commit.target),
      .c_ready(c_ready_i), .flush(flush)
    );
  end else begin : g_no_itt
    assign it_ok = 1'b1; assign it_hit_a = 1'b0; assign it_target = '0; assign c_ready_i = 1'b1;
  end
  assign it_hit = it_hit_a && !bp_static;
  assign bp_ready = c_ready_t && c_ready_i;

  // ---------------------------------------------------------------- control
  logic wait_flush;
  int   dr_cnt;
  always_comb begin
    dr_cnt = 0;
    for (int i = 0; i < DEC_W; i++) if (dr_valid[i]) dr_cnt++;
  end

  // the control-flow instruction of the group needs the predictor words
  logic need_dir, need_ind;
  logic can_fire;
  assign can_fire = pr_ready && !wait_flush && !flush && !bk_redirect && (dr_cnt == int'(rn_accept))
                    && fq_valid[0] && !(need_dir && !p_ok) && !(need_ind && !it_ok);

  function automatic logic [63:0] len_of(input uop_t u);
    return u.rvc ? 64'd2 : 64'd4;
  endfunction

  // the single control-flow instruction that may use the predictor this cycle
  int ci;
  always_comb begin
    ci = -1;
    for (int i = DEC_W - 1; i >= 0; i--) if (du[i].cf != CF_NONE) ci = i;
    p_pc = (ci >= 0) ? fq[ci].pc : fq[0].pc;
    need_dir = (ci >= 0) && fq_valid[ci] && du[ci].cf == CF_BR;
    need_ind = (ci >= 0) && fq_valid[ci] && (du[ci].cf == CF_JALR || (du[ci].cf == CF_CALL && du[ci].op == BR_JALR));
  end

  // quick control-flow check on raw fetch-queue bits (branch, jal, jalr and
  // their compressed forms); only steers the predictor read one cycle early
  function automatic logic raw_br(input logic [31:0] r);    // conditional branch
    if (r[1:0] == 2'b11) return r[6:0] == 7'b1100011;
    return r[1:0] == 2'b01 && (r[15:13] == 3'b110 || r[15:13] == 3'b111);
  endfunction
  function automatic logic raw_ind(input logic [31:0] r);   // jalr / c.jr / c.jalr
    if (r[1:0] == 2'b11) return r[6:0] == 7'b1100111;
    return r[1:0] == 2'b10 && r[15:13] == 3'b100 && r[6:2] == 5'd0 && r[11:7] != 5'd0;
  endfunction
  function automatic logic raw_cf(input logic [31:0] r);
    if (r[1:0] == 2'b11) return r[6:0] == 7'b1100011 || r[6:0] == 7'b1101111 || r[6:0] == 7'b1100111;
    if (r[1:0] == 2'b01) return r[15:13] == 3'b101 || r[15:13] == 3'b110 || r[15:13] == 3'b111;
    if (r[1:0] == 2'b10) return r[15:13] == 3'b100 && r[6:2] == 5'd0 && r[11:7] != 5'd0;
    return 1'b0;
  endfunction

  // per-slot prediction
  logic        pt    [DEC_W];
  logic [63:0] ptg   [DEC_W];
  logic [63:0] dnext [DEC_W], fnext [DEC_W];

  always_comb begin
    for (int i = 0; i < DEC_W; i++) begin
      pt[i]  = 1'b0;
      ptg[i] = fq[i].pc + du[i].imm;
      unique case (du[i].cf)
        // static (BP_DIR 2 or +bp-static): backward taken, forward not taken
        CF_BR:  pt[i] = (BP_DIR == 2 || bp_static) ? du[i].imm[63] : p_taken;
        CF_JAL: pt[i] = 1'b1;
        CF_CALL: begin
          if (du[i].op == BR_JAL) pt[i] = 1'b1;
          else if (i == ci && it_hit) begin pt[i] = 1'b1; ptg[i] = it_target; end
          else begin pt[i] = fq[i].btb_taken; ptg[i] = fq[i].btb_target; end
        end
        CF_RET: begin
          if (RAS_N > 0) begin pt[i] = 1'b1; ptg[i] = ras_s[ras_sp - 1'b1]; end
          else begin pt[i] = fq[i].btb_taken; ptg[i] = fq[i].btb_target; end
        end
        CF_JALR: begin
          if (i == ci && it_hit) begin pt[i] = 1'b1; ptg[i] = it_target; end
          else begin pt[i] = fq[i].btb_taken; ptg[i] = fq[i].btb_target; end
        end
        default: ;
      endcase
      dnext[i] = pt[i] ? ptg[i] : fq[i].pc + len_of(du[i]);
      fnext[i] = fq[i].btb_taken ? fq[i].btb_target : fq[i].pc + len_of(du[i]);
    end
  end

  // slot selection: in order, stop after a redirect or before a second
  // control-flow instruction
  logic take  [DEC_W];
  logic redir [DEC_W];
  int   ntake;
  always_comb begin
    logic stop, seen_cf;
    stop = !can_fire;
    seen_cf = 1'b0;
    ntake = 0;
    for (int i = 0; i < DEC_W; i++) begin
      take[i] = 1'b0; redir[i] = 1'b0;
      if (!stop && fq_valid[i] && !(seen_cf && du[i].cf != CF_NONE)) begin
        take[i]  = 1'b1;
        ntake    = i + 1;
        redir[i] = (dnext[i] != fnext[i]);
        if (du[i].cf != CF_NONE) seen_cf = 1'b1;
        if (redir[i]) stop = 1'b1;
      end else begin
        stop = 1'b1;
      end
    end
  end

  assign fq_deq = DEC_CW'(ntake);

  // next cycle's control-flow instruction: the first one in the group that
  // follows the slots taken now (fetch-queue entries, then the ones entering
  // it this cycle)
  always_comb begin
    int cnt;
    logic stop;
    cnt = 0;
    for (int k = 0; k < FQ_WIN; k++) if (fq_valid[k]) cnt = k + 1;
    r_valid = 1'b0; r_pc = '0; r_dir = 1'b0; r_ind = 1'b0;
    stop = flush || bk_redirect || (ntake != 0 && redir[ntake-1]);
    for (int j = 0; j < DEC_W; j++) begin
      int k;
      logic v;
      fetch_entry_t e;
      k = ntake + j;
      v = 1'b0; e = fq_in[0];
      if (k < cnt) begin v = 1'b1; e = fq[k]; end
      else if (k - cnt < FETCH_SLOTS && fq_in_v[k - cnt]) begin v = 1'b1; e = fq_in[k - cnt]; end
      if (!stop && v && raw_cf(e.raw) && !e.exc) begin
        r_valid = 1'b1; r_pc = e.pc; stop = 1'b1; r_dir = raw_br(e.raw); r_ind = raw_ind(e.raw);
      end
      if (!v) stop = 1'b1;
    end
  end

  always_comb begin
    dec_redirect = '0;
    for (int i = DEC_W - 1; i >= 0; i--)
      if (redir[i]) begin dec_redirect.valid = 1'b1; dec_redirect.pc = dnext[i]; end
  end

  // predictor speculative update
  always_comb begin
    s_valid  = (ci >= 0) && take[ci];
    s_cond   = (ci >= 0) && (du[ci].cf == CF_BR);
    s_taken  = s_cond ? pt[ci] : 1'b1;
    s_type   = (ci >= 0) ? bp_type(du[ci].cf, du[ci].op) : 2'd0;
    s_target = (ci >= 0) ? dnext[ci] : '0;
  end

  // BTB training (the redirecting / control-flow slot)
  always_comb begin
    btb_upd = '0;
    for (int i = DEC_W - 1; i >= 0; i--) begin
      if (take[i]) begin
        if (du[i].cf != CF_NONE && pt[i]) begin
          btb_upd.valid = 1'b1; btb_upd.pc = fq[i].pc; btb_upd.target = ptg[i];
          btb_upd.cond = (du[i].cf == CF_BR); btb_upd.taken = 1'b1;
          btb_upd.hit = fq[i].btb_hit; btb_upd.way = fq[i].btb_way;
          btb_upd.same_tgt = fq[i].btb_hit && (fq[i].btb_target == ptg[i]);
        end else if (fq[i].btb_taken && !(du[i].cf == CF_JALR || (du[i].cf == CF_CALL && du[i].op == BR_JALR))) begin
          btb_upd.valid = 1'b1; btb_upd.pc = fq[i].pc; btb_upd.target = fq[i].btb_target;
          btb_upd.cond = 1'b1; btb_upd.taken = 1'b0;
          btb_upd.hit = fq[i].btb_hit; btb_upd.way = fq[i].btb_way; btb_upd.same_tgt = 1'b1;
        end
      end
    end
  end

`ifdef KZ_TRACE
  import "DPI-C" function void kz_stat(input int id, input int n);
  always_ff @(posedge clk) if (rst_n) begin
    if (pr_ready && !wait_flush && !flush && !bk_redirect && (dr_cnt == int'(rn_accept)) && fq_valid[0] &&
        ((need_dir && !p_ok) || (need_ind && !it_ok))) kz_stat(ST_BP_WAIT, 1);
  end
`endif

  // ---------------------------------------------------------------- sequential
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < DEC_W; i++) begin dr_valid[i] <= 1'b0; dr_uop[i] <= '0; end
      wait_flush <= 1'b0;
      ras_sp <= '0; ras_cp <= '0; flush_d <= 1'b0;
      for (int i = 0; i < RAS_A; i++) begin ras_s[i] <= '0; ras_c[i] <= '0; end
    end else begin
      flush_d <= flush;
      // ---- committed RAS ----
      if (RAS_N > 0 && bp_commit.valid) begin
        if (bp_commit.cf == CF_CALL) begin
          ras_c[ras_cp] <= bp_commit.pc + (bp_commit.rvc ? 64'd2 : 64'd4);
          ras_cp <= ras_cp + 1'b1;
        end else if (bp_commit.cf == CF_RET) begin
          ras_cp <= ras_cp - 1'b1;
        end
      end
      // ---- speculative RAS ----
      if (flush_d) begin
        ras_s  <= ras_c;
        ras_sp <= ras_cp;
      end else if (RAS_N > 0 && s_valid) begin
        if (du[ci].cf == CF_CALL) begin
          ras_s[ras_sp] <= fq[ci].pc + len_of(du[ci]);
          ras_sp <= ras_sp + 1'b1;
        end else if (du[ci].cf == CF_RET) begin
          ras_sp <= ras_sp - 1'b1;
        end
      end

      // ---- decode -> rename register ----
      if (flush) begin
        for (int i = 0; i < DEC_W; i++) dr_valid[i] <= 1'b0;
        wait_flush <= 1'b0;
      end else if (bk_redirect) begin
        for (int i = 0; i < DEC_W; i++) dr_valid[i] <= 1'b0;
        wait_flush <= 1'b1;
      end else if (ntake != 0) begin
        for (int i = 0; i < DEC_W; i++) begin
          uop_t u;
          u = du[i];
          u.pred_taken  = pt[i];
          u.pred_target = ptg[i];
          u.btb_hit     = fq[i].btb_hit;
          u.btb_way     = fq[i].btb_way;
          dr_uop[i]   <= u;
          dr_valid[i] <= take[i];
        end
      end else if (rn_accept != 0) begin
        // shift out consumed slots
        for (int i = 0; i < DEC_W; i++) begin
          if (i + int'(rn_accept) < DEC_W) begin
            dr_uop[i]   <= dr_uop[i + int'(rn_accept)];
            dr_valid[i] <= dr_valid[i + int'(rn_accept)];
          end else begin
            dr_valid[i] <= 1'b0;
          end
        end
      end
    end
  end
endmodule
