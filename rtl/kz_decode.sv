// ============================================================================
// Decode stage: DEC_W-wide decode + authoritative branch prediction
//   * RVC expansion, full RV64GC decode
//   * TAGE-SC-L direction prediction, RAS for returns, direct targets
//     computed here, BTB target reused for indirect jumps
//   * at most one control-flow instruction per cycle (single predictor port)
//   * redirects fetch when its prediction differs from the BTB-steered path
// Output: a DEC_W-slot pipeline register towards rename.
// ============================================================================
module kz_decode
  import kz_pkg::*;
(
  input  logic              clk,
  input  logic              rst_n,
  // fetch queue
  input  logic              fq_valid [DEC_W],
  input  fetch_entry_t      fq       [DEC_W],
  output logic [DEC_CW-1:0] fq_deq,
  // CSR state
  input  logic              fs_off,
  // control
  input  logic              flush,          // commit flush (any)
  input  logic              bk_redirect,    // early mispredict redirect from execute
  output redirect_t         dec_redirect,
  // BTB training from decode
  output btb_upd_t          btb_upd,
  // commit-side predictor training
  input  bp_commit_t        bp_commit,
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
      .fs_off(fs_off),
      .uop(du[i])
    );
  end

  // ---------------------------------------------------------------- RAS
  localparam int RAS_N = 16;
  logic [63:0] ras_s [RAS_N];
  logic [63:0] ras_c [RAS_N];
  logic [3:0]  ras_sp, ras_cp;     // points to next free slot
  logic        flush_d;

  // ---------------------------------------------------------------- predictor
  logic        p_taken;
  logic        pr_ready;
  logic [63:0] p_pc;
  logic        s_valid, s_cond, s_taken;
  logic [1:0]  s_type;
  logic [63:0] s_target;

  kz_tage_sc_l u_bp (
    .clk, .rst_n,
    .p_pc(p_pc), .p_taken(p_taken), .p_src(pred_src),
    .s_valid(s_valid), .s_pc(p_pc), .s_type(s_type), .s_taken(s_taken), .s_target(s_target),
    .c_valid(bp_commit.valid), .c_pc(bp_commit.pc), .c_type(bp_commit.btype), .c_taken(bp_commit.taken),
    .c_target(bp_commit.target),
    .flush(flush), .ready(pr_ready)
  );

  // ---------------------------------------------------------------- indirect target predictor
  logic        it_hit;
  logic [63:0] it_target;
  kz_ittage u_itp (
    .clk, .rst_n,
    .p_pc(p_pc), .p_hit(it_hit), .p_target(it_target),
    .s_valid(s_valid), .s_pc(p_pc), .s_taken(s_taken), .s_target(s_target),
    .c_valid(bp_commit.valid), .c_train(bp_commit.btype == 2'd2 && bp_commit.cf != CF_RET),
    .c_pc(bp_commit.pc), .c_taken(bp_commit.taken), .c_target(bp_commit.target),
    .flush(flush)
  );

  // ---------------------------------------------------------------- control
  logic wait_flush;
  int   dr_cnt;
  always_comb begin
    dr_cnt = 0;
    for (int i = 0; i < DEC_W; i++) if (dr_valid[i]) dr_cnt++;
  end

  logic can_fire;
  assign can_fire = pr_ready && !wait_flush && !flush && !bk_redirect && (dr_cnt == int'(rn_accept))
                    && fq_valid[0];

  function automatic logic [63:0] len_of(input uop_t u);
    return u.rvc ? 64'd2 : 64'd4;
  endfunction

  // the single control-flow instruction that may use the predictor this cycle
  int ci;
  always_comb begin
    ci = -1;
    for (int i = DEC_W - 1; i >= 0; i--) if (du[i].cf != CF_NONE) ci = i;
    p_pc = (ci >= 0) ? fq[ci].pc : fq[0].pc;
  end

  // per-slot prediction
  logic        pt    [DEC_W];
  logic [63:0] ptg   [DEC_W];
  logic [63:0] dnext [DEC_W], fnext [DEC_W];

  always_comb begin
    for (int i = 0; i < DEC_W; i++) begin
      pt[i]  = 1'b0;
      ptg[i] = fq[i].pc + du[i].imm;
      unique case (du[i].cf)
        CF_BR:  pt[i] = p_taken;
        CF_JAL: pt[i] = 1'b1;
        CF_CALL: begin
          if (du[i].op == BR_JAL) pt[i] = 1'b1;
          else if (i == ci && it_hit) begin pt[i] = 1'b1; ptg[i] = it_target; end
          else begin pt[i] = fq[i].btb_taken; ptg[i] = fq[i].btb_target; end
        end
        CF_RET: begin pt[i] = 1'b1; ptg[i] = ras_s[ras_sp - 4'd1]; end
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
        end else if (fq[i].btb_taken && !(du[i].cf == CF_JALR || (du[i].cf == CF_CALL && du[i].op == BR_JALR))) begin
          btb_upd.valid = 1'b1; btb_upd.pc = fq[i].pc; btb_upd.target = fq[i].btb_target;
          btb_upd.cond = 1'b1; btb_upd.taken = 1'b0;
        end
      end
    end
  end

  // ---------------------------------------------------------------- sequential
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < DEC_W; i++) begin dr_valid[i] <= 1'b0; dr_uop[i] <= '0; end
      wait_flush <= 1'b0;
      ras_sp <= '0; ras_cp <= '0; flush_d <= 1'b0;
      for (int i = 0; i < RAS_N; i++) begin ras_s[i] <= '0; ras_c[i] <= '0; end
    end else begin
      flush_d <= flush;
      // ---- committed RAS ----
      if (bp_commit.valid) begin
        if (bp_commit.cf == CF_CALL) begin
          ras_c[ras_cp] <= bp_commit.pc + (bp_commit.rvc ? 64'd2 : 64'd4);
          ras_cp <= ras_cp + 4'd1;
        end else if (bp_commit.cf == CF_RET) begin
          ras_cp <= ras_cp - 4'd1;
        end
      end
      // ---- speculative RAS ----
      if (flush_d) begin
        ras_s  <= ras_c;
        ras_sp <= ras_cp;
      end else if (s_valid) begin
        if (du[ci].cf == CF_CALL) begin
          ras_s[ras_sp] <= fq[ci].pc + len_of(du[ci]);
          ras_sp <= ras_sp + 4'd1;
        end else if (du[ci].cf == CF_RET) begin
          ras_sp <= ras_sp - 4'd1;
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
