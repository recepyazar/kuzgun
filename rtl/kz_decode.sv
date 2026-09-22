// ============================================================================
// Decode stage: 2-wide decode + authoritative branch prediction
//   * RVC expansion, full RV64GC decode
//   * TAGE-SC-L direction prediction, RAS for returns, direct targets
//     computed here, BTB target reused for indirect jumps
//   * at most one control-flow instruction per cycle (single predictor port)
//   * redirects fetch when its prediction differs from the BTB-steered path
// Output: a 2-slot pipeline register towards rename.
// ============================================================================
module kz_decode
  import kz_pkg::*;
(
  input  logic         clk,
  input  logic         rst_n,
  // fetch queue
  input  logic [1:0]   fq_valid,
  input  logic [63:0]  fq_pc      [2],
  input  logic [31:0]  fq_raw     [2],
  input  logic         fq_btb_taken [2],
  input  logic [63:0]  fq_btb_target[2],
  input  logic         fq_exc     [2],
  input  logic [5:0]   fq_cause   [2],
  input  logic [63:0]  fq_tval    [2],
  output logic [1:0]   fq_deq,
  // CSR state
  input  logic         fs_off,
  // control
  input  logic         flush,          // commit flush (any)
  input  logic         bk_redirect,    // early mispredict redirect from execute
  output logic         dec_redirect,
  output logic [63:0]  dec_redirect_pc,
  // BTB training from decode
  output logic         btb_upd,
  output logic [63:0]  btb_upd_pc,
  output logic [63:0]  btb_upd_target,
  output logic         btb_upd_cond,
  output logic         btb_upd_taken,
  // commit-side predictor training
  input  logic         c_valid,
  input  logic [63:0]  c_pc,
  input  cf_e          c_cf,
  input  logic         c_taken,
  input  logic         c_rvc,
  // to rename
  output logic [1:0]   dr_valid,
  output uop_t         dr_uop [2],
  input  logic [1:0]   rn_accept,      // number of dr slots consumed this cycle
  // stats
  output logic [2:0]   pred_src
);
  // ---------------------------------------------------------------- decoders
  uop_t        du [2];
  logic [31:0] ex [2];
  logic        exill [2];
  logic        isrvc [2];
  for (genvar i = 0; i < 2; i++) begin : g_dec
    assign isrvc[i] = (fq_raw[i][1:0] != 2'b11);
    kz_rvc_expand u_rvc (.ci(fq_raw[i][15:0]), .instr(ex[i]), .illegal(exill[i]));
    kz_decoder u_dec (
      .pc(fq_pc[i]),
      .instr(isrvc[i] ? ex[i] : fq_raw[i]),
      .raw(isrvc[i] ? {16'd0, fq_raw[i][15:0]} : fq_raw[i]),
      .rvc(isrvc[i]),
      .rvc_illegal(isrvc[i] && exill[i]),
      .fetch_exc(fq_exc[i]), .fetch_cause(fq_cause[i]), .fetch_tval(fq_tval[i]),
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

  kz_tage_sc_l u_bp (
    .clk, .rst_n,
    .p_pc(p_pc), .p_taken(p_taken), .p_src(pred_src),
    .s_valid(s_valid), .s_pc(p_pc), .s_cond(s_cond), .s_taken(s_taken),
    .c_valid(c_valid), .c_pc(c_pc), .c_cond(c_cf == CF_BR), .c_taken(c_taken),
    .flush(flush), .ready(pr_ready)
  );

  // ---------------------------------------------------------------- control
  logic wait_flush;
  logic [1:0] dr_cnt_after;
  assign dr_cnt_after = 2'(dr_valid[0]) + 2'(dr_valid[1]) - rn_accept;

  logic can_fire;
  assign can_fire = pr_ready && !wait_flush && !flush && !bk_redirect && (dr_cnt_after == 2'd0)
                    && fq_valid[0];

  function automatic logic [63:0] len_of(input uop_t u);
    return u.rvc ? 64'd2 : 64'd4;
  endfunction

  // per-slot prediction
  logic        pt  [2];
  logic [63:0] ptg [2];
  logic [63:0] dnext [2], fnext [2];

  always_comb begin
    logic ctrl0;
    ctrl0 = (du[0].cf != CF_NONE);
    p_pc = ctrl0 ? fq_pc[0] : fq_pc[1];
    for (int i = 0; i < 2; i++) begin
      pt[i]  = 1'b0;
      ptg[i] = fq_pc[i] + du[i].imm;
      unique case (du[i].cf)
        CF_BR:  pt[i] = p_taken;
        CF_JAL: pt[i] = 1'b1;
        CF_CALL: begin
          if (du[i].op == BR_JAL) pt[i] = 1'b1;
          else begin pt[i] = fq_btb_taken[i]; ptg[i] = fq_btb_target[i]; end
        end
        CF_RET: begin pt[i] = 1'b1; ptg[i] = ras_s[ras_sp - 4'd1]; end
        CF_JALR: begin pt[i] = fq_btb_taken[i]; ptg[i] = fq_btb_target[i]; end
        default: ;
      endcase
      dnext[i] = pt[i] ? ptg[i] : fq_pc[i] + len_of(du[i]);
      fnext[i] = fq_btb_taken[i] ? fq_btb_target[i] : fq_pc[i] + len_of(du[i]);
    end
  end

  logic take0, take1, redir0, redir1;
  always_comb begin
    take0  = can_fire;
    redir0 = take0 && (dnext[0] != fnext[0]);
    take1  = take0 && !redir0 && fq_valid[1] && (du[0].cf == CF_NONE);
    redir1 = take1 && (dnext[1] != fnext[1]);
  end

  assign fq_deq = take1 ? 2'd2 : (take0 ? 2'd1 : 2'd0);
  assign dec_redirect    = redir0 || redir1;
  assign dec_redirect_pc = redir0 ? dnext[0] : dnext[1];

  // predictor speculative update
  always_comb begin
    int ci;
    ci = (du[0].cf != CF_NONE) ? 0 : 1;
    s_valid = (ci == 0) ? (take0 && du[0].cf != CF_NONE) : (take1 && du[1].cf != CF_NONE);
    s_cond  = (du[ci].cf == CF_BR);
    s_taken = s_cond ? pt[ci] : 1'b1;
  end

  // BTB training
  always_comb begin
    btb_upd = 1'b0; btb_upd_pc = '0; btb_upd_target = '0; btb_upd_cond = 1'b0; btb_upd_taken = 1'b0;
    for (int i = 1; i >= 0; i--) begin
      logic tk;
      tk = (i == 0) ? take0 : take1;
      if (tk) begin
        if (du[i].cf != CF_NONE && pt[i]) begin
          btb_upd = 1'b1; btb_upd_pc = fq_pc[i]; btb_upd_target = ptg[i];
          btb_upd_cond = (du[i].cf == CF_BR); btb_upd_taken = 1'b1;
        end else if (fq_btb_taken[i] && !(du[i].cf == CF_JALR || (du[i].cf == CF_CALL && du[i].op == BR_JALR))) begin
          btb_upd = 1'b1; btb_upd_pc = fq_pc[i]; btb_upd_target = fq_btb_target[i];
          btb_upd_cond = 1'b1; btb_upd_taken = 1'b0;
        end
      end
    end
  end

  // ---------------------------------------------------------------- sequential
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      dr_valid <= '0;
      dr_uop[0] <= '0; dr_uop[1] <= '0;
      wait_flush <= 1'b0;
      ras_sp <= '0; ras_cp <= '0; flush_d <= 1'b0;
      for (int i = 0; i < RAS_N; i++) begin ras_s[i] <= '0; ras_c[i] <= '0; end
    end else begin
      flush_d <= flush;
      // ---- committed RAS ----
      if (c_valid) begin
        if (c_cf == CF_CALL) begin
          ras_c[ras_cp] <= c_pc + (c_rvc ? 64'd2 : 64'd4);
          ras_cp <= ras_cp + 4'd1;
        end else if (c_cf == CF_RET) begin
          ras_cp <= ras_cp - 4'd1;
        end
      end
      // ---- speculative RAS ----
      if (flush_d) begin
        ras_s  <= ras_c;
        ras_sp <= ras_cp;
      end else if (s_valid) begin
        int ci;
        ci = (du[0].cf != CF_NONE) ? 0 : 1;
        if (du[ci].cf == CF_CALL) begin
          ras_s[ras_sp] <= fq_pc[ci] + len_of(du[ci]);
          ras_sp <= ras_sp + 4'd1;
        end else if (du[ci].cf == CF_RET) begin
          ras_sp <= ras_sp - 4'd1;
        end
      end

      // ---- decode -> rename register ----
      if (flush) begin
        dr_valid <= '0;
        wait_flush <= 1'b0;
      end else if (bk_redirect) begin
        dr_valid <= '0;
        wait_flush <= 1'b1;
      end else if (take0) begin
        uop_t u0, u1;
        u0 = du[0]; u1 = du[1];
        u0.pred_taken = pt[0]; u0.pred_target = ptg[0];
        u1.pred_taken = pt[1]; u1.pred_target = ptg[1];
        dr_uop[0] <= u0;
        dr_uop[1] <= u1;
        dr_valid  <= {take1, 1'b1};
      end else begin
        // shift out consumed slots
        if (rn_accept == 2'd1) begin
          dr_uop[0] <= dr_uop[1];
          dr_valid  <= {1'b0, dr_valid[1]};
        end else if (rn_accept == 2'd2) begin
          dr_valid <= '0;
        end
      end
    end
  end
endmodule
