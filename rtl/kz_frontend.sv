// ============================================================================
// Frontend: fetch PC, ITLB, 16 KiB 4-way I-cache, block-based 2-way BTB, RVC
// pre-decode (with 32-bit instructions straddling fetch blocks) and the fetch
// queue.
//
// One aligned FETCH_BYTES block is fetched per cycle.  The BTB (indexed by
// block) steers fetch with zero bubbles.  The authoritative prediction happens
// in the decode stage (TAGE-SC-L + RAS) which may redirect fetch.
//
// The I$ is non-blocking: IC_MSHR line fills can be outstanding, so a fill
// started on a wrong path never delays the miss of the correct path (it just
// completes in the background and installs its line), and a tagged next-line
// prefetcher (degree IC_PF_DEG, within the 4 KiB page) runs ahead of fetch.
// An optional fetch-directed prefetcher (FDIP, +fdip) walks the BTB-predicted
// path up to IC_RA_BYTES ahead of fetch, one fetch block per cycle (second
// BTB and ITLB read port), and queues every line on that path that is not in
// the I$; it keeps working while fetch waits for a miss.
// A fill is also forwarded straight to fetch in the cycle it arrives.
// mem_cfg.inb_off restores the blocking I$ (one fill at a time, no prefetch).
// ============================================================================
module kz_frontend
  import kz_pkg::*;
#(
  parameter int BTB_ENTRIES = 512
) (
  input  logic          clk,
  input  logic          rst_n,
  input  mem_cfg_t      mem_cfg,
  input  redirect_t     redirect,        // backend or decode
  input  logic          ic_flush,        // fence.i
  input  logic          tlb_flush,
  input  csr_state_t    csr,
  // PTW
  output ptw_req_t      ptw_req,
  input  ptw_rsp_t      ptw_rsp,
  // I-cache refill
  output line_req_t     mem_req,
  input  line_rsp_t     mem_rsp,
  // BTB update
  input  btb_upd_t      btb_upd,
  // fetch queue output
  output logic          fq_valid [DEC_W],
  output fetch_entry_t  fq       [DEC_W],
  input  logic [DEC_CW-1:0] fq_deq,
  // statistics
  output logic          stat_ic_stall,   // fetch wants a line that is not in the I$
  output logic          stat_itlb_stall  // fetch waits for a page walk
);
  localparam int NDW = FETCH_BYTES / 8;        // dwords per fetch block

  // --------------------------------------------------------------------------
  // Fetch queue storage
  // --------------------------------------------------------------------------
  localparam int FQW = $clog2(FQ_SIZE);
  fetch_entry_t   fqm [FQ_SIZE];
  logic [FQW-1:0] fq_head, fq_tail;
  logic [FQW:0]   fq_cnt;

  for (genvar i = 0; i < DEC_W; i++) begin : g_fqo
    assign fq_valid[i] = (fq_cnt > i);
    assign fq[i]       = fqm[FQW'(fq_head + i)];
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
  // fetch-directed prefetch (run-ahead) state
  localparam int RA_MAX = IC_RA_BYTES / FETCH_BYTES;
  logic        ra_v, ra_lv;
  logic [63:0] ra_pc;
  logic [7:0]  ra_n;              // fetch blocks ahead of fpc
  logic [49:0] ra_last;           // last line looked at
  logic        ra_tlb_hit;
  logic [43:0] ra_tlb_ppn;
  logic [7:0]  ra_tlb_perm;
  logic        xlat;
  assign xlat = csr.sv39 && (csr.priv != PRIV_M);

  kz_tlb #(.ENTRIES(8)) u_itlb (
    .clk, .rst_n, .flush(tlb_flush),
    .l_vpn(fpc[38:12]), .l_hit(tlb_hit), .l_ppn(tlb_ppn), .l_perm(tlb_perm),
    .l2_vpn(ra_pc[38:12]), .l2_hit(ra_tlb_hit), .l2_ppn(ra_tlb_ppn), .l2_perm(ra_tlb_perm),
    .f_valid(ptw_rsp.valid && !ptw_rsp.is_d && !ptw_rsp.pf && !ptw_rsp.af), .f(ptw_rsp)
  );

  // --------------------------------------------------------------------------
  // I-cache arrays
  // --------------------------------------------------------------------------
  localparam int IC_SETS = 64, IC_WAYS = 4;
  logic [43:0]  ic_tag   [IC_SETS][IC_WAYS];
  logic         ic_valid [IC_SETS][IC_WAYS];
  logic [63:0]  ic_data  [IC_SETS][IC_WAYS][8];
  logic [1:0]   ic_rr    [IC_SETS];

  logic         ic_pfb   [IC_SETS][IC_WAYS];   // prefetched line, not yet fetched from

  // I$ fills in flight (non-blocking)
  localparam int IMW = $clog2(IC_MSHR);
  typedef enum logic [1:0] { I_FREE, I_REQ, I_WAIT } ist_e;
  ist_e         im_st   [IC_MSHR];
  logic [49:0]  im_line [IC_MSHR];
  logic         im_pf   [IC_MSHR];     // allocated by the prefetcher
  logic         im_drop [IC_MSHR];     // fence.i while in flight: do not install
  // next-line prefetch queue
  localparam int IPQ = 8;
  logic [49:0]  ipq_line [IPQ];
  logic [2:0]   ipq_head, ipq_tail;
  logic [3:0]   ipq_cnt;

  // --------------------------------------------------------------------------
  // BTB: 2-way set-associative, indexed by fetch block.  Each way holds one
  // branch (slot = halfword offset) so two branches of one block coexist.
  // --------------------------------------------------------------------------
  localparam int BWAYS = 2;
  localparam int BSETS = BTB_ENTRIES / BWAYS;
  localparam int BW = $clog2(BSETS);
  logic               btb_v    [BSETS][BWAYS];
  logic [19:0]        btb_tag  [BSETS][BWAYS];
  logic [FSLOT_W-1:0] btb_slot [BSETS][BWAYS];
  logic [63:0]        btb_tgt  [BSETS][BWAYS];
  logic               btb_cond [BSETS][BWAYS];
  logic [1:0]         btb_ctr  [BSETS][BWAYS];
  logic               btb_lru  [BSETS];          // way to replace next

  function automatic logic [BW-1:0] btb_idx(input logic [63:0] a); return a[FOFF_W +: BW]; endfunction
  function automatic logic [19:0]   btb_tg (input logic [63:0] a);
    return a[31:12] ^ {8'd0, a[FOFF_W+BW +: 12]};
  endfunction
  function automatic logic [FSLOT_W-1:0] slot_of(input logic [63:0] a); return a[FOFF_W-1:1]; endfunction

  logic [BW-1:0]      bi;
  logic               b_taken;
  logic [FSLOT_W-1:0] b_slot;
  logic [63:0]        b_tgt;
  assign bi = btb_idx(fpc);
  always_comb begin
    b_taken = 1'b0; b_slot = '1; b_tgt = '0;
    for (int w = 0; w < BWAYS; w++) begin
      logic tk;
      tk = btb_v[bi][w] && (btb_tag[bi][w] == btb_tg(fpc)) && (btb_slot[bi][w] >= slot_of(fpc)) &&
           (!btb_cond[bi][w] || btb_ctr[bi][w][1]);
      if (tk && (!b_taken || btb_slot[bi][w] < b_slot)) begin
        b_taken = 1'b1; b_slot = btb_slot[bi][w]; b_tgt = btb_tgt[bi][w];
      end
    end
  end

  // second BTB read: the run-ahead pointer (one fetch block per cycle)
  logic               ra_taken;
  logic [FSLOT_W-1:0] ra_slot;
  logic [63:0]        ra_tgt;
  logic [BW-1:0]      rbi;
  assign rbi = btb_idx(ra_pc);
  always_comb begin
    ra_taken = 1'b0; ra_slot = '1; ra_tgt = '0;
    for (int w = 0; w < BWAYS; w++) begin
      logic tk;
      tk = btb_v[rbi][w] && (btb_tag[rbi][w] == btb_tg(ra_pc)) && (btb_slot[rbi][w] >= slot_of(ra_pc)) &&
           (!btb_cond[rbi][w] || btb_ctr[rbi][w][1]);
      if (tk && (!ra_taken || btb_slot[rbi][w] < ra_slot)) begin
        ra_taken = 1'b1; ra_slot = btb_slot[rbi][w]; ra_tgt = btb_tgt[rbi][w];
      end
    end
  end

  // --------------------------------------------------------------------------
  // Fetch datapath (combinational)
  // --------------------------------------------------------------------------
  logic        va_bad;
  logic [55:0] pa;
  logic        f_pf, f_af, ptw_af_hit;
  logic        need_ptw;
  logic        ic_hit, ic_arr_hit, ic_fill_hit;
  logic [1:0]  ic_way;
  logic [IMW-1:0] fid;
  assign fid = mem_rsp.rid[IMW-1:0];
  logic [FETCH_BYTES*8-1:0] fblk;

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
        if (csr.priv == PRIV_U && !tlb_perm[4]) f_pf = 1'b1;
        if (csr.priv == PRIV_S &&  tlb_perm[4]) f_pf = 1'b1;
      end
    end
  end
  assign ptw_af_hit = xlat && !tlb_hit && pf_v && pf_vpn == fpc[38:12] && pf_cause == EXC_IACCESS;
  assign f_af = !f_pf && !need_ptw && (ptw_af_hit || !(is_dram({8'd0, pa}) || is_brom({8'd0, pa})));

  always_comb begin
    ic_arr_hit = 1'b0;
    ic_way = '0;
    for (int w = 0; w < IC_WAYS; w++)
      if (ic_valid[pa[11:6]][w] && ic_tag[pa[11:6]][w] == pa[55:12]) begin ic_arr_hit = 1'b1; ic_way = 2'(w); end
    // the missing line arrives on the fill port this cycle: fetch from it directly
    ic_fill_hit = mem_rsp.rvalid && im_st[fid] == I_WAIT && !im_drop[fid] && im_line[fid] == pa[55:6] && !ic_flush;
    ic_hit = ic_arr_hit || ic_fill_hit;
    for (int k = 0; k < NDW; k++) begin
      logic [2:0] j;
      j = 3'(pa[5:3] & ~3'(NDW - 1)) + 3'(k);
      fblk[k*64 +: 64] = ic_arr_hit ? ic_data[pa[11:6]][ic_way][j] : mem_rsp.rdata[j*64 +: 64];
    end
  end

  // pre-decode
  fetch_entry_t pe [FETCH_SLOTS];
  logic [FSLOT_W:0] pn;
  logic [63:0] next_fpc;
  logic        n_carry_v;
  logic [15:0] n_carry_half;
  logic [63:0] n_carry_pc;
  logic        n_carry_btb;
  logic [63:0] n_carry_tgt;

  always_comb begin
    logic [63:0] blk;
    logic [15:0] h [FETCH_SLOTS];
    int pos;
    logic stop;
    blk = fpc & ~64'(FETCH_BYTES - 1);
    for (int k = 0; k < FETCH_SLOTS; k++) h[k] = fblk[16*k +: 16];
    for (int k = 0; k < FETCH_SLOTS; k++) pe[k] = '0;
    pn = '0;
    stop = 1'b0;
    next_fpc = blk + 64'(FETCH_BYTES);
    n_carry_v = 1'b0; n_carry_half = '0; n_carry_pc = '0; n_carry_btb = 1'b0; n_carry_tgt = '0;
    pos = int'(slot_of(fpc));
    if (carry_v) begin
      pe[0].pc  = carry_pc;
      pe[0].raw = {h[0], carry_half};
      pe[0].btb_taken  = carry_btb;
      pe[0].btb_target = carry_tgt;
      pn  = 1;
      pos = 1;
      if (carry_btb) begin
        stop = 1'b1;
        next_fpc = carry_tgt;
      end
    end
    for (int k = 0; k < FETCH_SLOTS; k++) begin
      logic tk;
      tk = b_taken && (b_slot == FSLOT_W'(k));
      if (!stop && pos == k) begin
        if (h[k][1:0] != 2'b11) begin
          pe[FSLOT_W'(pn)].pc  = blk + 64'(2*k);
          pe[FSLOT_W'(pn)].raw = {16'd0, h[k]};
          pe[FSLOT_W'(pn)].btb_taken  = tk;
          pe[FSLOT_W'(pn)].btb_target = b_tgt;
          pn  = pn + 1;
          pos = k + 1;
          if (tk) begin stop = 1'b1; next_fpc = b_tgt; end
        end else if (k < FETCH_SLOTS - 1) begin
          pe[FSLOT_W'(pn)].pc  = blk + 64'(2*k);
          pe[FSLOT_W'(pn)].raw = {h[k+1], h[k]};
          pe[FSLOT_W'(pn)].btb_taken  = tk;
          pe[FSLOT_W'(pn)].btb_target = b_tgt;
          pn  = pn + 1;
          pos = k + 2;
          if (tk) begin stop = 1'b1; next_fpc = b_tgt; end
        end else begin
          n_carry_v    = 1'b1;
          n_carry_half = h[k];
          n_carry_pc   = blk + 64'(2*k);
          n_carry_btb  = tk;
          n_carry_tgt  = b_tgt;
          stop = 1'b1;
        end
      end
    end
  end

  // fault entry
  fetch_entry_t fault_e;
  always_comb begin
    fault_e = '0;
    fault_e.pc    = carry_v ? carry_pc : fpc;
    fault_e.exc   = 1'b1;
    fault_e.cause = f_pf ? EXC_IPAGE : EXC_IACCESS;
    fault_e.tval  = fpc;
    fault_e.raw   = 32'h0000_0003;   // treated as a 32-bit instruction
  end

  logic fq_room;
  assign fq_room = (fq_cnt + FETCH_SLOTS <= FQ_SIZE);

  logic do_fault, do_fetch;
  assign do_fault = !halted && fq_room && (f_pf || f_af);
  assign do_fetch = !halted && fq_room && !f_pf && !f_af && !need_ptw && ic_hit;

  assign ptw_req.valid = !halted && need_ptw;
  assign ptw_req.vpn   = fpc[38:12];

  // --------------------------------------------------------------------------
  // I$ misses, fills and next-line prefetch
  // --------------------------------------------------------------------------
  logic f_want;                 // fetch needs the line at pa
  assign f_want = !halted && !f_pf && !f_af && !need_ptw;
  assign stat_ic_stall   = f_want && !ic_hit;
  assign stat_itlb_stall = !halted && need_ptw;
  logic ipf_en;
  assign ipf_en = !mem_cfg.ipf_off && !mem_cfg.inb_off;

  logic           im_free_v, im_busy, d_mh;
  logic [IMW-1:0] im_free_i, d_mi;
  logic [IMW:0]   im_nfree;
  logic [49:0]    pq_l;
  logic           pq_arr, pq_mh;
  always_comb begin
    im_free_v = 1'b0; im_free_i = '0; im_nfree = '0; im_busy = 1'b0;
    d_mh = 1'b0; d_mi = '0; pq_mh = 1'b0;
    pq_l = ipq_line[ipq_head];
    for (int i = IC_MSHR - 1; i >= 0; i--) begin
      if (im_st[i] == I_FREE) begin im_free_v = 1'b1; im_free_i = IMW'(i); im_nfree = im_nfree + 1'b1; end
      else im_busy = 1'b1;
      if (im_st[i] != I_FREE && !im_drop[i] && im_line[i] == pa[55:6]) begin d_mh = 1'b1; d_mi = IMW'(i); end
      if (im_st[i] != I_FREE && !im_drop[i] && im_line[i] == pq_l) pq_mh = 1'b1;
    end
    pq_arr = 1'b0;
    for (int w = 0; w < IC_WAYS; w++)
      if (ic_valid[pq_l[5:0]][w] && ic_tag[pq_l[5:0]][w] == pq_l[49:6]) pq_arr = 1'b1;
  end

  // demand miss: new fill, or a late prefetch that becomes a demand fill
  logic d_alloc, d_late;
  assign d_alloc = f_want && !ic_hit && !d_mh && im_free_v && !redirect.valid && !ic_flush &&
                   (!mem_cfg.inb_off || !im_busy);
  assign d_late  = f_want && !ic_hit && d_mh && im_pf[d_mi];
  // prefetch queue head: drop if present / in flight, else take an MSHR (one stays free)
  logic pq_alloc, pq_pop;
  assign pq_alloc = ipf_en && ipq_cnt != 0 && !pq_arr && !pq_mh && !d_alloc && im_nfree > 1 && !ic_flush;
  assign pq_pop   = ipq_cnt != 0 && (pq_arr || pq_mh || pq_alloc);

  // prefetch candidates: on a demand miss the next IC_PF_DEG lines, on the
  // first fetch from a prefetched line the line IC_PF_DEG ahead
  logic        tag_hit_pf;
  assign tag_hit_pf = do_fetch && ic_arr_hit && ic_pfb[pa[11:6]][ic_way];
  logic        pc_v [IC_PF_DEG];
  logic [49:0] pc_l [IC_PF_DEG];
  always_comb begin
    for (int k = 0; k < IC_PF_DEG; k++) begin
      pc_v[k] = 1'b0; pc_l[k] = '0;
      if (ipf_en && (d_alloc || d_late)) begin
        pc_l[k] = pa[55:6] + 50'(k + 1); pc_v[k] = 1'b1;
      end else if (ipf_en && tag_hit_pf && k == 0) begin
        pc_l[k] = pa[55:6] + 50'(IC_PF_DEG); pc_v[k] = 1'b1;
      end
      if (pc_l[k][49:6] != pa[55:12]) pc_v[k] = 1'b0;      // stay inside the page
    end
  end

  // fetch-directed prefetch: translate the run-ahead block and decide
  logic        fdip_en;
  assign fdip_en = ipf_en && mem_cfg.fdip_on;
  logic [55:0] ra_pa;
  logic        ra_ok;             // translated, executable, cacheable
  logic        ra_arr, ra_mh, ra_need, ra_step;
  logic [49:0] ra_line;
  always_comb begin
    ra_ok = 1'b1;
    ra_pa = ra_pc[55:0];
    if (xlat) begin
      ra_pa = {ra_tlb_ppn, ra_pc[11:0]};
      if (ra_pc[63:39] != {25{ra_pc[38]}} || !ra_tlb_hit) ra_ok = 1'b0;
      else if (!ra_tlb_perm[0] || !ra_tlb_perm[3] || !ra_tlb_perm[6] ||
               (csr.priv == PRIV_U && !ra_tlb_perm[4]) || (csr.priv == PRIV_S && ra_tlb_perm[4])) ra_ok = 1'b0;
    end
    if (!(is_dram({8'd0, ra_pa}) || is_brom({8'd0, ra_pa}))) ra_ok = 1'b0;
    ra_line = ra_pa[55:6];
    ra_arr = 1'b0; ra_mh = 1'b0;
    for (int w = 0; w < IC_WAYS; w++)
      if (ic_valid[ra_line[5:0]][w] && ic_tag[ra_line[5:0]][w] == ra_line[49:6]) ra_arr = 1'b1;
    for (int i = 0; i < IC_MSHR; i++)
      if (im_st[i] != I_FREE && !im_drop[i] && im_line[i] == ra_line) ra_mh = 1'b1;
    ra_need = !(ra_lv && ra_last == ra_line) && !ra_arr && !ra_mh;
    // advance one block per cycle while ahead of fetch is below the limit;
    // wait for queue room (leave space for the next-line candidates)
    ra_step = fdip_en && ra_v && ra_ok && ra_n < 8'(RA_MAX) && !redirect.valid && !ic_flush &&
              !(ra_need && ipq_cnt > 4'(IPQ - IC_PF_DEG - 1));
  end

  logic [IMW-1:0] rq_i;
  logic           rq_v;
  always_comb begin
    rq_v = 1'b0; rq_i = '0;
    for (int i = IC_MSHR - 1; i >= 0; i--) if (im_st[i] == I_REQ) begin rq_v = 1'b1; rq_i = IMW'(i); end
    mem_req = '0;
    mem_req.valid = rq_v;
    mem_req.id    = MID_IC | MID_W'(rq_i);
    mem_req.addr  = {im_line[rq_i], 6'd0};
  end

  // --------------------------------------------------------------------------
  // Sequential
  // --------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      fpc <= RESET_PC; halted <= 1'b0;
      carry_v <= 1'b0; carry_half <= '0; carry_pc <= '0; carry_btb <= 1'b0; carry_tgt <= '0;
      fq_head <= '0; fq_tail <= '0; fq_cnt <= '0;
      for (int i = 0; i < FQ_SIZE; i++) fqm[i] <= '0;
      pf_v <= 1'b0; pf_vpn <= '0; pf_cause <= '0;
      for (int i = 0; i < IC_MSHR; i++) begin im_st[i] <= I_FREE; im_line[i] <= '0; im_pf[i] <= 1'b0; im_drop[i] <= 1'b0; end
      ipq_head <= '0; ipq_tail <= '0; ipq_cnt <= '0;
      ra_v <= 1'b1; ra_pc <= RESET_PC; ra_n <= '0; ra_lv <= 1'b0; ra_last <= '0;
      for (int s = 0; s < IC_SETS; s++) begin
        ic_rr[s] <= '0;
        for (int w = 0; w < IC_WAYS; w++) begin
          ic_valid[s][w] <= 1'b0; ic_tag[s][w] <= '0; ic_pfb[s][w] <= 1'b0;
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
      if (ptw_rsp.valid && !ptw_rsp.is_d && (ptw_rsp.pf || ptw_rsp.af)) begin
        pf_v <= 1'b1; pf_vpn <= ptw_rsp.vpn; pf_cause <= ptw_rsp.pf ? EXC_IPAGE : EXC_IACCESS;
      end
      if (tlb_flush) pf_v <= 1'b0;

      // ---------------- fetch queue ----------------
      begin
        logic [FQW:0] cnt;
        logic [FQW-1:0] tl;
        cnt = fq_cnt - (FQW+1)'(fq_deq);
        tl  = fq_tail;
        fq_head <= fq_head + FQW'(fq_deq);
        if (redirect.valid) begin
          fq_head <= '0; fq_tail <= '0; cnt = '0;
        end else if (do_fault) begin
          fqm[tl] <= fault_e;
          tl = tl + 1'b1; cnt = cnt + 1'b1;
          fq_tail <= tl;
        end else if (do_fetch) begin
          for (int k = 0; k < FETCH_SLOTS; k++) if (k < pn) fqm[FQW'(tl + k)] <= pe[k];
          fq_tail <= tl + FQW'(pn);
          cnt = cnt + (FQW+1)'(pn);
        end
        fq_cnt <= cnt;
      end

      // ---------------- fetch pc ----------------
      if (redirect.valid) begin
        fpc <= redirect.pc; halted <= 1'b0; carry_v <= 1'b0; pf_v <= 1'b0;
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

      // ---------------- I-cache fills ----------------
      if (tag_hit_pf) ic_pfb[pa[11:6]][ic_way] <= 1'b0;
      if (rq_v && mem_rsp.gnt) im_st[rq_i] <= I_WAIT;
      if (mem_rsp.rvalid) begin
        logic [5:0] s;
        logic [1:0] vw;
        logic found;
        s = im_line[fid][5:0];
        found = 1'b0; vw = ic_rr[s];
        for (int w = 0; w < IC_WAYS; w++) if (!found && !ic_valid[s][w]) begin found = 1'b1; vw = 2'(w); end
        if (!im_drop[fid] && !ic_flush) begin
          if (!found) ic_rr[s] <= ic_rr[s] + 1'b1;
          ic_valid[s][vw] <= 1'b1;
          ic_tag[s][vw]   <= im_line[fid][49:6];
          ic_pfb[s][vw]   <= im_pf[fid] && !ic_fill_hit;
          for (int i = 0; i < 8; i++) ic_data[s][vw][i] <= mem_rsp.rdata[i*64 +: 64];
        end
        im_st[fid] <= I_FREE;
      end
      if (d_alloc || pq_alloc) begin
        im_st[im_free_i]   <= I_REQ;
        im_line[im_free_i] <= d_alloc ? pa[55:6] : pq_l;
        im_pf[im_free_i]   <= !d_alloc;
        im_drop[im_free_i] <= 1'b0;
      end
      if (d_late) im_pf[d_mi] <= 1'b0;
      // prefetch queue (new candidates are dropped when it is full)
      begin
        logic [3:0] cnt;
        logic [2:0] hd, tl;
        cnt = ipq_cnt; hd = ipq_head; tl = ipq_tail;
        if (pq_pop) begin hd = hd + 1'b1; cnt = cnt - 1'b1; end
        if (ra_step && ra_need) begin ipq_line[tl] <= ra_line; tl = tl + 1'b1; cnt = cnt + 1'b1; end
        for (int k = 0; k < IC_PF_DEG; k++)
          if (pc_v[k] && cnt != 4'(IPQ)) begin ipq_line[tl] <= pc_l[k]; tl = tl + 1'b1; cnt = cnt + 1'b1; end
        ipq_head <= hd; ipq_tail <= tl; ipq_cnt <= cnt;
      end
      // run-ahead pointer
      if (redirect.valid) begin
        ra_v <= 1'b1; ra_pc <= redirect.pc; ra_n <= '0; ra_lv <= 1'b0;
      end else begin
        logic [7:0] n;
        n = ra_n;
        if (ra_step) begin
          ra_pc   <= ra_taken ? ra_tgt : ((ra_pc & ~64'(FETCH_BYTES - 1)) + 64'(FETCH_BYTES));
          ra_last <= ra_line; ra_lv <= 1'b1;
          n = n + 1'b1;
        end
        if (do_fetch) begin
          if (n == 0) begin ra_pc <= next_fpc; ra_lv <= 1'b0; end   // fetch caught up (not run ahead)
          else n = n - 1'b1;
        end
        ra_n <= n;
      end
      if (ic_flush) begin
        for (int s = 0; s < IC_SETS; s++) for (int w = 0; w < IC_WAYS; w++) ic_valid[s][w] <= 1'b0;
        for (int i = 0; i < IC_MSHR; i++) if (im_st[i] != I_FREE) im_drop[i] <= 1'b1;
        ipq_head <= '0; ipq_tail <= '0; ipq_cnt <= '0;
      end

      // ---------------- BTB update ----------------
      if (btb_upd.valid) begin
        logic [BW-1:0] ui;
        logic hit;
        int hw, aw;
        ui = btb_idx(btb_upd.pc);
        hit = 1'b0; hw = 0;
        for (int w = 0; w < BWAYS; w++)
          if (btb_v[ui][w] && btb_tag[ui][w] == btb_tg(btb_upd.pc) && btb_slot[ui][w] == slot_of(btb_upd.pc)) begin
            hit = 1'b1; hw = w;
          end
        if (btb_upd.taken) begin
          aw = hit ? hw : int'(btb_lru[ui]);
          if (!hit) for (int w = BWAYS - 1; w >= 0; w--) if (!btb_v[ui][w]) aw = w;
          btb_v[ui][aw]    <= 1'b1;
          btb_tag[ui][aw]  <= btb_tg(btb_upd.pc);
          btb_slot[ui][aw] <= slot_of(btb_upd.pc);
          btb_tgt[ui][aw]  <= btb_upd.target;
          btb_cond[ui][aw] <= btb_upd.cond;
          btb_ctr[ui][aw]  <= (hit && btb_cond[ui][aw]) ? ((btb_ctr[ui][aw] == 2'd3) ? 2'd3 : btb_ctr[ui][aw] + 2'd1) : 2'd2;
          btb_lru[ui]      <= (aw == 0);
        end else if (hit) begin
          if (btb_ctr[ui][hw] == 2'd0) btb_v[ui][hw] <= 1'b0;
          else btb_ctr[ui][hw] <= btb_ctr[ui][hw] - 2'd1;
        end
      end
    end
  end
`ifdef KZ_TRACE
  import "DPI-C" function void kz_stat(input int id, input int n);
  always_ff @(posedge clk) if (rst_n) begin
    if (do_fetch) kz_stat(ST_IC_ACC, 1);
    if (d_alloc) kz_stat(ST_IC_MISS, 1);
    if (f_want && fq_room && !ic_hit) kz_stat(ST_IC_STALL, 1);
    if (pq_alloc) kz_stat(ST_IPF_ISSUE, 1);
    if (tag_hit_pf) kz_stat(ST_IPF_USEFUL, 1);
    if (d_late) kz_stat(ST_IPF_LATE, 1);
    if (ra_step && ra_need) kz_stat(ST_FDIP_Q, 1);
  end
`endif
endmodule
