// ============================================================================
// Frontend: fetch PC, ITLB, 16 KiB 4-way I-cache, block-based BTB, RVC
// pre-decode (with 32-bit instructions straddling 8-byte fetch blocks) and a
// 16-entry fetch queue.
//
// One aligned 8-byte block is fetched per cycle.  The BTB (indexed by block)
// steers fetch with zero bubbles.  The authoritative prediction happens in
// the decode stage (TAGE-SC-L + RAS) which may redirect fetch.
// ============================================================================
module kz_frontend
  import kz_pkg::*;
#(
  parameter int BTB_ENTRIES = 512
) (
  input  logic         clk,
  input  logic         rst_n,
  // redirect (backend or decode)
  input  logic         redirect,
  input  logic [63:0]  redirect_pc,
  // fence.i
  input  logic         ic_flush,
  input  logic         tlb_flush,
  // translation control
  input  logic [1:0]   priv,
  input  logic         sv39,
  // PTW
  output logic         ptw_req,
  output logic [26:0]  ptw_vpn,
  input  logic         ptw_rsp_valid,
  input  logic         ptw_rsp_is_d,
  input  logic         ptw_rsp_pf,
  input  logic         ptw_rsp_af,
  input  logic [26:0]  ptw_rsp_vpn,
  input  logic [43:0]  ptw_rsp_ppn,
  input  logic [1:0]   ptw_rsp_level,
  input  logic [7:0]   ptw_rsp_perm,
  // I-cache refill
  output logic         mem_req,
  output logic [55:0]  mem_addr,
  input  logic         mem_gnt,
  input  logic         mem_rvalid,
  input  logic [511:0] mem_rdata,
  // BTB update
  input  logic         btb_upd,
  input  logic [63:0]  btb_upd_pc,
  input  logic [63:0]  btb_upd_target,
  input  logic         btb_upd_cond,
  input  logic         btb_upd_taken,
  // fetch queue output
  output logic [1:0]   fq_valid,
  output logic [63:0]  fq_pc      [2],
  output logic [31:0]  fq_raw     [2],
  output logic         fq_btb_taken [2],
  output logic [63:0]  fq_btb_target[2],
  output logic         fq_exc     [2],
  output logic [5:0]   fq_cause   [2],
  output logic [63:0]  fq_tval    [2],
  input  logic [1:0]   fq_deq
);
  // --------------------------------------------------------------------------
  // Fetch queue storage
  // --------------------------------------------------------------------------
  typedef struct packed {
    logic [63:0] pc;
    logic [31:0] raw;
    logic        btb_taken;
    logic [63:0] btb_target;
    logic        exc;
    logic [5:0]  cause;
    logic [63:0] tval;
  } fe_t;

  localparam int FQW = $clog2(FQ_SIZE);
  fe_t            fq [FQ_SIZE];
  logic [FQW-1:0] fq_head, fq_tail;
  logic [FQW:0]   fq_cnt;

  for (genvar i = 0; i < 2; i++) begin : g_fqo
    fe_t e;
    assign e = fq[FQW'(fq_head + i)];
    assign fq_valid[i]      = (fq_cnt > i);
    assign fq_pc[i]         = e.pc;
    assign fq_raw[i]        = e.raw;
    assign fq_btb_taken[i]  = e.btb_taken;
    assign fq_btb_target[i] = e.btb_target;
    assign fq_exc[i]        = e.exc;
    assign fq_cause[i]      = e.cause;
    assign fq_tval[i]       = e.tval;
  end

  // --------------------------------------------------------------------------
  // Fetch state
  // --------------------------------------------------------------------------
  logic [63:0] fpc;
  logic        halted;          // after pushing a fault; wait for redirect
  logic        carry_v;
  logic [15:0] carry_half;
  logic [63:0] carry_pc;
  logic        carry_btb;       // the straddling instruction is predicted taken
  logic [63:0] carry_tgt;

  // PTW fault latch
  logic        pf_v;
  logic [26:0] pf_vpn;
  logic [5:0]  pf_cause;

  // --------------------------------------------------------------------------
  // ITLB
  // --------------------------------------------------------------------------
  logic        tlb_hit;
  logic [43:0] tlb_ppn;
  logic [7:0]  tlb_perm;
  logic        xlat;
  assign xlat = sv39 && (priv != PRIV_M);

  kz_tlb #(.ENTRIES(8)) u_itlb (
    .clk, .rst_n, .flush(tlb_flush),
    .l_vpn(fpc[38:12]), .l_hit(tlb_hit), .l_ppn(tlb_ppn), .l_perm(tlb_perm),
    .f_valid(ptw_rsp_valid && !ptw_rsp_is_d && !ptw_rsp_pf && !ptw_rsp_af),
    .f_vpn(ptw_rsp_vpn), .f_ppn(ptw_rsp_ppn), .f_level(ptw_rsp_level), .f_perm(ptw_rsp_perm)
  );

  // --------------------------------------------------------------------------
  // I-cache arrays
  // --------------------------------------------------------------------------
  localparam int IC_SETS = 64, IC_WAYS = 4;
  logic [43:0]  ic_tag   [IC_SETS][IC_WAYS];
  logic         ic_valid [IC_SETS][IC_WAYS];
  logic [63:0]  ic_data  [IC_SETS][IC_WAYS][8];
  logic [1:0]   ic_rr    [IC_SETS];

  typedef enum logic [1:0] { R_IDLE, R_REQ, R_WAIT } rst_e;
  rst_e        rf_st;
  logic [55:0] rf_addr;
  logic        rf_drop;

  // --------------------------------------------------------------------------
  // BTB
  // --------------------------------------------------------------------------
  // 2-way set-associative, indexed by 8-byte fetch block.  Each way holds
  // one branch (slot = halfword offset) so two branches of one block coexist.
  localparam int BWAYS = 2;
  localparam int BSETS = BTB_ENTRIES / BWAYS;
  localparam int BW = $clog2(BSETS);
  logic          btb_v    [BSETS][BWAYS];
  logic [19:0]   btb_tag  [BSETS][BWAYS];
  logic [1:0]    btb_slot [BSETS][BWAYS];
  logic [63:0]   btb_tgt  [BSETS][BWAYS];
  logic          btb_cond [BSETS][BWAYS];
  logic [1:0]    btb_ctr  [BSETS][BWAYS];
  logic          btb_lru  [BSETS];          // way to replace next

  function automatic logic [BW-1:0] btb_idx(input logic [63:0] a); return a[3 +: BW]; endfunction
  function automatic logic [19:0]   btb_tg (input logic [63:0] a); return a[31:12] ^ {8'd0, a[3+BW +: 12]}; endfunction

  logic [BW-1:0] bi;
  logic          b_taken;
  logic [1:0]    b_slot;
  logic [63:0]   b_tgt;
  assign bi = btb_idx(fpc);
  always_comb begin
    b_taken = 1'b0; b_slot = 2'd3; b_tgt = '0;
    for (int w = 0; w < BWAYS; w++) begin
      logic tk;
      tk = btb_v[bi][w] && (btb_tag[bi][w] == btb_tg(fpc)) && (btb_slot[bi][w] >= fpc[2:1]) &&
           (!btb_cond[bi][w] || btb_ctr[bi][w][1]);
      if (tk && (!b_taken || btb_slot[bi][w] < b_slot)) begin
        b_taken = 1'b1; b_slot = btb_slot[bi][w]; b_tgt = btb_tgt[bi][w];
      end
    end
  end

  // --------------------------------------------------------------------------
  // Fetch datapath (combinational)
  // --------------------------------------------------------------------------
  logic        va_bad;
  logic [55:0] pa;
  logic        f_pf, f_af;
  logic        need_ptw;
  logic        ic_hit;
  logic [1:0]  ic_way;
  logic [63:0] dword;

  assign va_bad = xlat && (fpc[63:39] != {25{fpc[38]}});

  always_comb begin
    f_pf = 1'b0;
    need_ptw = 1'b0;
    pa = fpc[55:0];
    if (xlat) begin
      pa = {tlb_ppn, fpc[11:0]};
      if (va_bad) f_pf = 1'b1;
      else if (!tlb_hit) begin
        if (pf_v && pf_vpn == fpc[38:12]) f_pf = (pf_cause == EXC_IPAGE);
        else need_ptw = 1'b1;
      end else begin
        // V, X, A; U-bit vs privilege
        if (!tlb_perm[0] || !tlb_perm[3] || !tlb_perm[6]) f_pf = 1'b1;
        if (priv == PRIV_U && !tlb_perm[4]) f_pf = 1'b1;
        if (priv == PRIV_S &&  tlb_perm[4]) f_pf = 1'b1;
      end
    end
  end
  // access fault: PTW access fault or PMA
  logic ptw_af_hit;
  assign ptw_af_hit = xlat && !tlb_hit && pf_v && pf_vpn == fpc[38:12] && pf_cause == EXC_IACCESS;
  assign f_af = !f_pf && !need_ptw && (ptw_af_hit || !(is_dram({8'd0, pa}) || is_brom({8'd0, pa})));

  always_comb begin
    ic_hit = 1'b0;
    ic_way = '0;
    for (int w = 0; w < IC_WAYS; w++)
      if (ic_valid[pa[11:6]][w] && ic_tag[pa[11:6]][w] == pa[55:12]) begin ic_hit = 1'b1; ic_way = 2'(w); end
  end
  assign dword = ic_data[pa[11:6]][ic_way][pa[5:3]];

  // pre-decode
  fe_t         pe [4];
  logic [2:0]  pn;
  logic [63:0] next_fpc;
  logic        n_carry_v;
  logic [15:0] n_carry_half;
  logic [63:0] n_carry_pc;
  logic        n_carry_btb;
  logic [63:0] n_carry_tgt;

  always_comb begin
    logic [63:0] blk;
    logic [15:0] h [4];
    int pos;
    logic stop;
    blk = {fpc[63:3], 3'b000};
    for (int k = 0; k < 4; k++) h[k] = dword[16*k +: 16];
    for (int k = 0; k < 4; k++) pe[k] = '0;
    pn = '0;
    stop = 1'b0;
    next_fpc = blk + 64'd8;
    n_carry_v = 1'b0; n_carry_half = '0; n_carry_pc = '0; n_carry_btb = 1'b0; n_carry_tgt = '0;
    pos = int'(fpc[2:1]);
    if (carry_v) begin
      pe[0].pc  = carry_pc;
      pe[0].raw = {h[0], carry_half};
      pe[0].btb_taken  = carry_btb;
      pe[0].btb_target = carry_tgt;
      pn  = 3'd1;
      pos = 1;
      if (carry_btb) begin
        stop = 1'b1;
        next_fpc = carry_tgt;
      end
    end
    for (int k = 0; k < 4; k++) begin
      logic tk;
      tk = b_taken && (b_slot == 2'(k));
      if (!stop && pos == k) begin
        if (h[k][1:0] != 2'b11) begin
          pe[2'(pn)].pc  = blk + 64'(2*k);
          pe[2'(pn)].raw = {16'd0, h[k]};
          pe[2'(pn)].btb_taken  = tk;
          pe[2'(pn)].btb_target = b_tgt;
          pn  = pn + 3'd1;
          pos = k + 1;
          if (tk) begin stop = 1'b1; next_fpc = b_tgt; end
        end else if (k < 3) begin
          pe[2'(pn)].pc  = blk + 64'(2*k);
          pe[2'(pn)].raw = {h[k+1], h[k]};
          pe[2'(pn)].btb_taken  = tk;
          pe[2'(pn)].btb_target = b_tgt;
          pn  = pn + 3'd1;
          pos = k + 2;
          if (tk) begin stop = 1'b1; next_fpc = b_tgt; end
        end else begin
          n_carry_v    = 1'b1;
          n_carry_half = h[3];
          n_carry_pc   = blk + 64'd6;
          n_carry_btb  = tk;
          n_carry_tgt  = b_tgt;
          stop = 1'b1;
        end
      end
    end
  end

  // fault entry
  fe_t fault_e;
  always_comb begin
    fault_e = '0;
    fault_e.pc    = carry_v ? carry_pc : fpc;
    fault_e.exc   = 1'b1;
    fault_e.cause = (f_pf) ? EXC_IPAGE : EXC_IACCESS;
    fault_e.tval  = fpc;
    fault_e.raw   = 32'h0000_0003;   // treated as a 32-bit instruction
  end

  logic fq_room;
  assign fq_room = (fq_cnt + 4 <= FQ_SIZE);

  logic do_fault, do_fetch;
  assign do_fault = !halted && fq_room && (f_pf || f_af || ptw_af_hit);
  assign do_fetch = !halted && fq_room && !f_pf && !f_af && !ptw_af_hit && !need_ptw && ic_hit;

  assign ptw_req = !halted && need_ptw && !ptw_af_hit;
  assign ptw_vpn = fpc[38:12];

  // refill request
  logic start_refill;
  assign start_refill = !halted && !f_pf && !f_af && !ptw_af_hit && !need_ptw && !ic_hit && rf_st == R_IDLE;
  assign mem_req  = (rf_st == R_REQ);
  assign mem_addr = {rf_addr[55:6], 6'd0};

  // --------------------------------------------------------------------------
  // Sequential
  // --------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      fpc <= RESET_PC; halted <= 1'b0;
      carry_v <= 1'b0; carry_half <= '0; carry_pc <= '0; carry_btb <= 1'b0; carry_tgt <= '0;
      fq_head <= '0; fq_tail <= '0; fq_cnt <= '0;
      for (int i = 0; i < FQ_SIZE; i++) fq[i] <= '0;
      pf_v <= 1'b0; pf_vpn <= '0; pf_cause <= '0;
      rf_st <= R_IDLE; rf_addr <= '0; rf_drop <= 1'b0;
      for (int s = 0; s < IC_SETS; s++) begin
        ic_rr[s] <= '0;
        for (int w = 0; w < IC_WAYS; w++) begin
          ic_valid[s][w] <= 1'b0; ic_tag[s][w] <= '0;
          for (int i = 0; i < 8; i++) ic_data[s][w][i] <= '0;
        end
      end
      for (int i = 0; i < BSETS; i++) begin
        btb_lru[i] <= 1'b0;
        for (int w = 0; w < BWAYS; w++) begin
          btb_v[i][w] <= 1'b0; btb_tag[i][w] <= '0; btb_slot[i][w] <= '0; btb_tgt[i][w] <= '0;
          btb_cond[i][w] <= 1'b0; btb_ctr[i][w] <= '0;
        end
      end
    end else begin
      // ---------------- PTW response latch ----------------
      if (ptw_rsp_valid && !ptw_rsp_is_d && (ptw_rsp_pf || ptw_rsp_af)) begin
        pf_v <= 1'b1; pf_vpn <= ptw_rsp_vpn; pf_cause <= ptw_rsp_pf ? EXC_IPAGE : EXC_IACCESS;
      end
      if (tlb_flush) pf_v <= 1'b0;

      // ---------------- fetch queue ----------------
      begin
        logic [FQW:0] cnt;
        logic [FQW-1:0] tl;
        cnt = fq_cnt - fq_deq;
        tl  = fq_tail;
        fq_head <= fq_head + FQW'(fq_deq);
        if (redirect) begin
          fq_head <= '0; fq_tail <= '0; cnt = '0;
        end else if (do_fault) begin
          fq[tl] <= fault_e;
          tl = tl + 1'b1; cnt = cnt + 1'b1;
          fq_tail <= tl;
        end else if (do_fetch) begin
          for (int k = 0; k < 4; k++) if (k < pn) fq[FQW'(tl + k)] <= pe[k];
          fq_tail <= tl + FQW'(pn);
          cnt = cnt + (FQW+1)'(pn);
        end
        fq_cnt <= cnt;
      end

      // ---------------- fetch pc ----------------
      if (redirect) begin
        fpc <= redirect_pc; halted <= 1'b0; carry_v <= 1'b0; pf_v <= 1'b0;
      end else if (do_fault) begin
        halted <= 1'b1; carry_v <= 1'b0;
      end else if (do_fetch) begin
        fpc          <= next_fpc;
        carry_v      <= n_carry_v;
        carry_half   <= n_carry_half;
        carry_pc     <= n_carry_pc;
        carry_btb    <= n_carry_btb;
        carry_tgt    <= n_carry_tgt;
      end

      // ---------------- I-cache refill ----------------
      unique case (rf_st)
        R_IDLE: if (start_refill && !redirect && !ic_flush) begin rf_st <= R_REQ; rf_addr <= pa; rf_drop <= 1'b0; end
        R_REQ:  if (mem_gnt) rf_st <= R_WAIT;
        R_WAIT: if (mem_rvalid) begin
          logic [5:0] s;
          logic [1:0] vw;
          logic found;
          s = rf_addr[11:6];
          found = 1'b0; vw = ic_rr[s];
          for (int w = 0; w < IC_WAYS; w++) if (!found && !ic_valid[s][w]) begin found = 1'b1; vw = 2'(w); end
          if (!found) ic_rr[s] <= ic_rr[s] + 1'b1;
          if (!rf_drop && !ic_flush) begin
            ic_valid[s][vw] <= 1'b1;
            ic_tag[s][vw]   <= rf_addr[55:12];
            for (int i = 0; i < 8; i++) ic_data[s][vw][i] <= mem_rdata[i*64 +: 64];
          end
          rf_st <= R_IDLE;
        end
        default: rf_st <= R_IDLE;
      endcase
      if (ic_flush) begin
        for (int s = 0; s < IC_SETS; s++) for (int w = 0; w < IC_WAYS; w++) ic_valid[s][w] <= 1'b0;
        if (rf_st != R_IDLE) rf_drop <= 1'b1;
      end

      // ---------------- BTB update ----------------
      if (btb_upd) begin
        logic [BW-1:0] ui;
        logic hit;
        int hw, aw;
        ui = btb_idx(btb_upd_pc);
        hit = 1'b0; hw = 0;
        for (int w = 0; w < BWAYS; w++)
          if (btb_v[ui][w] && btb_tag[ui][w] == btb_tg(btb_upd_pc) && btb_slot[ui][w] == btb_upd_pc[2:1]) begin
            hit = 1'b1; hw = w;
          end
        if (btb_upd_taken) begin
          aw = hit ? hw : int'(btb_lru[ui]);
          if (!hit) for (int w = BWAYS - 1; w >= 0; w--) if (!btb_v[ui][w]) aw = w;
          btb_v[ui][aw]    <= 1'b1;
          btb_tag[ui][aw]  <= btb_tg(btb_upd_pc);
          btb_slot[ui][aw] <= btb_upd_pc[2:1];
          btb_tgt[ui][aw]  <= btb_upd_target;
          btb_cond[ui][aw] <= btb_upd_cond;
          btb_ctr[ui][aw]  <= (hit && btb_cond[ui][aw]) ? ((btb_ctr[ui][aw] == 2'd3) ? 2'd3 : btb_ctr[ui][aw] + 2'd1) : 2'd2;
          btb_lru[ui]      <= (aw == 0);
        end else if (hit) begin
          if (btb_ctr[ui][hw] == 2'd0) btb_v[ui][hw] <= 1'b0;
          else btb_ctr[ui][hw] <= btb_ctr[ui][hw] - 2'd1;
        end
      end
    end
  end
endmodule
