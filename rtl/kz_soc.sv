// ============================================================================
// Simulation SoC: NUM_HARTS cores + memory subsystem (L2 + DRAM model) +
// CLINT (per-hart msip / mtimecmp) + UART (16550 subset, RX / THRE
// interrupts) + PLIC (M and S context per hart).
// The dbg_st_* and perf_* ports show hart 0; every hart's stores also go to
// the testbench through kz_trace_store (lock-step store checking).
// ============================================================================
module kz_soc
  import kz_pkg::*;
#(
  parameter int MEM_LAT = 100,     // DRAM latency in core cycles (+mem-lat=)
  parameter int MEM_II  = 4,       // cycles per 64 B line transfer (+mem-ii=)
  parameter int RTC_DIV = 100      // cycles per mtime tick (100 MHz core, 1 MHz timebase)
) (
  input  logic        clk,
  input  logic        rst_n,
  output logic        dbg_st_valid,
  output logic [55:0] dbg_st_addr,
  output logic [63:0] dbg_st_data,
  output logic [7:0]  dbg_st_mask,
  output logic [63:0] perf_cycles,
  output logic [63:0] perf_instret,
  output logic [63:0] perf_cond_br,
  output logic [63:0] perf_cond_misp,
  output logic [63:0] perf_jalr,
  output logic [63:0] perf_jalr_misp,
  output logic [63:0] perf_dec_redirect
);
  import "DPI-C" function void    kz_uart_putc(input byte c);
  import "DPI-C" function int     kz_uart_getc();          // -1: no input (testbench +uart-rx)
  import "DPI-C" function void    kz_finish(input int hart, input int code, input longint cycles,
                                            input longint instret);
  import "DPI-C" function void    kz_trace_store(input int hart, input longint addr, input longint data,
                                                 input byte mask);

  localparam int NH = NUM_HARTS;
  line_req_t    ic_req [NH], dc_req [NH];
  line_rsp_t    ic_rsp [NH], dc_rsp [NH];
  io_req_t      io_req [NH];
  io_rsp_t      io_rsp [NH];
  logic         mtip [NH], msip [NH];
  logic         meip [NH], seip [NH];   // PLIC: M / S external interrupt
  logic         wfi_wait [NH];  // hart idles in WFI
  logic         fast_idle;    // +fast-idle: jump mtime to the next mtimecmp while every hart idles
  logic [63:0]  mtime, mtimecmp [NH];
  perf_t        perf [NH];
  // D$ coherence channels (COH)
  coh_a_t dca [NH]; logic dca_rdy [NH];
  coh_b_t dcb [NH]; logic dcb_rdy [NH];
  coh_c_t dcc [NH]; logic dcc_rdy [NH];
  coh_d_t dcd [NH]; logic dcd_rdy [NH];
  coh_e_t dce [NH]; logic dce_rdy [NH];
  logic         st_v [NH];
  logic [55:0]  st_a [NH];
  logic [63:0]  st_d [NH];
  logic [7:0]   st_m [NH];

  // Run-time memory-system knobs (plusargs):
  //   +mem-lat=N  DRAM latency, request accept -> data (default MEM_LAT)
  //   +mem-ii=N   cycles per 64 B DRAM transfer (default MEM_II)
  //   +no-l2 +no-nb +no-pf   chicken bits, see mem_cfg_t
  //   +pf-dist=N  prefetch distance in lines (1..15)
  //   +no-inb     blocking I$ (one refill at a time, no I-prefetch)
  //   +no-ipf     no I$ prefetch at all
  //   +csr-flush-all  flush on every CSR write (the original behaviour)
  //   +no-ldwake  wake load consumers at write-back only (no early wakeup)
  //   +bp-1rd     predictor arrays with one read port (updates compete with predictions)
  //   +bp-static  static branch prediction (backward taken), no indirect predictor
  // Verification stress (DRAM model only):
  //   +mem-jitter=N  0..N extra cycles per DRAM read (in order)
  //   +mem-stall=P   DRAM refuses a request with probability P/128
  //   +stress-seed=S seed for both
  logic [15:0] mem_lat;
  logic [7:0]  mem_ii;
  logic [7:0]  mem_jitter;
  logic [6:0]  mem_stall;
  logic [31:0] stress_seed;
  mem_cfg_t    mem_cfg;
  // report the build's ISA to the testbench (Spike configuration for +cosim)
  import "DPI-C" function void kz_cfg_isa(input longint misa, input int zba, input int zbb, input int zbs);
  initial kz_cfg_isa(MISA_IMPL, int'(HAS_ZBA), int'(HAS_ZBB), int'(HAS_ZBS));
  import "DPI-C" function void kz_cfg_harts(input int n);
  initial kz_cfg_harts(NUM_HARTS);
  import "DPI-C" function void kz_cfg_pmp(input int n);
  initial kz_cfg_pmp(PMP_N);
  initial begin
    int v;
    mem_lat = 16'(MEM_LAT);
    mem_ii  = 8'(MEM_II);
    mem_cfg = '0;
    mem_jitter = '0; mem_stall = '0; stress_seed = '0;
    if ($value$plusargs("mem-jitter=%d", v)) mem_jitter = 8'(v);
    if ($value$plusargs("mem-stall=%d", v))  mem_stall  = 7'(v);
    if ($value$plusargs("stress-seed=%d", v)) stress_seed = 32'(v);
    if ($value$plusargs("mem-lat=%d", v)) mem_lat = 16'(v);
    if ($value$plusargs("mem-ii=%d", v))  mem_ii  = 8'(v);
    if ($test$plusargs("no-l2")) mem_cfg.l2_off = 1'b1;
    if ($test$plusargs("no-nb")) mem_cfg.nb_off = 1'b1;
    if ($test$plusargs("no-pf")) mem_cfg.pf_off = 1'b1;
    mem_cfg.pf_dist = 4'd8;
    if ($value$plusargs("pf-dist=%d", v)) mem_cfg.pf_dist = 4'(v);
    if ($test$plusargs("no-inb")) mem_cfg.inb_off = 1'b1;
    if ($test$plusargs("no-ipf")) mem_cfg.ipf_off = 1'b1;
    if ($test$plusargs("csr-flush-all")) mem_cfg.csr_flush_all = 1'b1;
    if ($test$plusargs("no-ldwake")) mem_cfg.ldwake_off = 1'b1;
    if ($test$plusargs("bp-1rd")) mem_cfg.bp_1rd = 1'b1;
    if ($test$plusargs("bp-static")) mem_cfg.bp_static = 1'b1;
    fast_idle = $test$plusargs("fast-idle") != 0;
  end


  for (genvar h = 0; h < NH; h++) begin : g_hart
    kz_core u_core (
      .clk, .rst_n, .mem_cfg,
      .ic_req(ic_req[h]), .ic_rsp(ic_rsp[h]), .dc_req(dc_req[h]), .dc_rsp(dc_rsp[h]),
      .dc_a(dca[h]), .dc_a_rdy(dca_rdy[h]), .dc_b(dcb[h]), .dc_b_rdy(dcb_rdy[h]), .dc_c(dcc[h]),
      .dc_c_rdy(dcc_rdy[h]), .dc_d(dcd[h]), .dc_d_rdy(dcd_rdy[h]), .dc_e(dce[h]), .dc_e_rdy(dce_rdy[h]),
      .io_req(io_req[h]), .io_rsp(io_rsp[h]),
      .mtip(mtip[h]), .msip(msip[h]), .meip(meip[h]), .seip(seip[h]), .mtime, .hartid(HID_W'(h)),
      .dbg_st_valid(st_v[h]), .dbg_st_addr(st_a[h]), .dbg_st_data(st_d[h]), .dbg_st_mask(st_m[h]),
      .wfi_wait(wfi_wait[h]), .perf(perf[h])
    );
    // (an LR / SC / AMO ownership request is a store with no bytes: not traced)
    always_ff @(posedge clk) if (rst_n && st_v[h] && st_m[h] != '0) kz_trace_store(h, 64'(st_a[h]), st_d[h], st_m[h]);
  end
  assign dbg_st_valid      = st_v[0];
  assign dbg_st_addr       = st_a[0];
  assign dbg_st_data       = st_d[0];
  assign dbg_st_mask       = st_m[0];
  assign perf_cycles       = perf[0].cycles;
  assign perf_instret      = perf[0].instret;
  assign perf_cond_br      = perf[0].cond_br;
  assign perf_cond_misp    = perf[0].cond_misp;
  assign perf_jalr         = perf[0].jalr;
  assign perf_jalr_misp    = perf[0].jalr_misp;
  assign perf_dec_redirect = perf[0].dec_redirect;

  // ------------------------------------------------------------------ memory
  kz_memsys u_mem (
    .clk, .rst_n, .cfg(mem_cfg), .mem_lat, .mem_ii, .mem_jitter, .mem_stall, .stress_seed,
    .ic_req, .ic_rsp, .dc_req, .dc_rsp,
    .dc_a(dca), .dc_a_rdy(dca_rdy), .dc_b(dcb), .dc_b_rdy(dcb_rdy), .dc_c(dcc), .dc_c_rdy(dcc_rdy),
    .dc_d(dcd), .dc_d_rdy(dcd_rdy), .dc_e(dce), .dc_e_rdy(dce_rdy)
  );

  // ------------------------------------------------------------------ IO
  logic [15:0] rtc_div;
  logic [7:0]  u_dll, u_dlm, u_ier, u_lcr, u_mcr, u_scr;
  logic        u_rx_v;                 // receive holding register full (LSR.DR)
  logic        u_thre;                 // THR-empty interrupt pending (TX is instant)
  logic        u_irq;                  // UART interrupt line (PLIC source 1)
  logic [7:0]  u_rx_d;
  logic [11:0] u_rx_poll;              // ask the testbench for input every 4096 cycles
  logic        io_pend;
  logic [63:0] io_rd;
  logic io_gnt;
  // one IO access at a time, harts in round-robin order
  logic [HID_W-1:0] io_rr, io_h, io_ph;  // next hart to favour, chosen hart, hart of the pending read
  io_req_t          io_q;              // the chosen request
  always_comb begin
    io_h = io_rr; io_q = '0;
    for (int k = NH - 1; k >= 0; k--) begin
      int h;
      h = (int'(io_rr) + k) % NH;
      if (io_req[h].valid) io_h = HID_W'(h);
    end
    io_q = io_req[io_h];
  end
  assign io_gnt = io_q.valid && !io_pend;
  for (genvar h = 0; h < NH; h++) begin : g_io
    assign io_rsp[h] = '{gnt: io_gnt && io_h == HID_W'(h), rvalid: io_pend && io_ph == HID_W'(h), rdata: io_rd};
    assign mtip[h] = (mtime >= mtimecmp[h]);
  end
  // +fast-idle: the earliest timer of all harts
  logic [63:0] cmp_min;
  logic        all_wfi;
  always_comb begin
    cmp_min = '1; all_wfi = 1'b1;
    for (int h = 0; h < NH; h++) begin
      if (mtimecmp[h] < cmp_min) cmp_min = mtimecmp[h];
      all_wfi &= wfi_wait[h];
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mtime <= '0; rtc_div <= '0; io_pend <= 1'b0; io_rd <= '0; io_rr <= '0; io_ph <= '0;
      for (int h = 0; h < NH; h++) begin mtimecmp[h] <= '1; msip[h] <= 1'b0; end
      u_dll <= '0; u_dlm <= '0; u_ier <= '0; u_lcr <= '0; u_mcr <= '0; u_scr <= '0;
      u_rx_v <= 1'b0; u_rx_d <= '0; u_rx_poll <= '0; u_thre <= 1'b0;
    end else begin
      rtc_div <= rtc_div + 1'b1;
      if (rtc_div == 16'(RTC_DIV - 1)) begin rtc_div <= '0; mtime <= mtime + 1; end
      // simulation speed-up: nothing to do until the next timer interrupt
      // (time only appears to run faster; jumps of at most 1 s, so a
      // disabled timer (mtimecmp = -1) is never jumped to)
      if (fast_idle && all_wfi && cmp_min > mtime + 1 && cmp_min - mtime < 64'd1000000) begin
        mtime <= cmp_min; rtc_div <= '0;
      end
      io_pend <= io_gnt;
      if (io_gnt) begin io_ph <= io_h; io_rr <= HID_W'((int'(io_h) + 1) % NH); end
      u_rx_poll <= u_rx_poll + 1'b1;
      if (!u_rx_v && u_rx_poll == '0) begin
        int c;
        c = kz_uart_getc();
        if (c >= 0) begin u_rx_v <= 1'b1; u_rx_d <= 8'(c); end
      end
      if (io_gnt) begin
        logic [63:0] a, wd, rdv;
        logic [63:0] bm;
        a  = {8'd0, io_q.addr};
        for (int b = 0; b < 8; b++) bm[b*8 +: 8] = {8{io_q.mask[b]}};
        wd = io_q.wdata;
        rdv = '0;
        if (a >= CLINT_BASE && a < CLINT_BASE + CLINT_SIZE) begin
          // msip of hart h at 0x0 + 4h (two harts per dword), mtimecmp at
          // 0x4000 + 8h, mtime at 0xBFF8
          if (a[15:14] == 2'b00) begin
            for (int l = 0; l < 2; l++) begin
              int h;
              h = 2 * int'(a[13:3]) + l;
              if (h < NH) begin
                rdv[32*l] = msip[h];
                if (io_q.we && io_q.mask[4*l]) msip[h] <= wd[32*l];
              end
            end
          end else if (a[15:3] >= 13'h0800 && int'(a[15:3]) < 'h800 + NH) begin
            int h;
            h = int'(a[15:3]) - 'h800;
            rdv = mtimecmp[h];
            if (io_q.we) mtimecmp[h] <= (mtimecmp[h] & ~bm) | (wd & bm);
          end else if ({a[15:3], 3'b000} == 16'hBFF8) begin
            rdv = mtime; if (io_q.we) mtime <= (mtime & ~bm) | (wd & bm);
          end
        end else if (a >= PLIC_BASE && a < PLIC_BASE + PLIC_SIZE) begin
          rdv = pl_rd;                         // (state: the PLIC block below)
        end else if (a >= TEST_BASE && a < TEST_BASE + TEST_SIZE) begin
          // sifive,test0: 0x5555 pass/poweroff, (code<<16)|0x3333 fail, 0x7777 reset
          if (io_q.we && a[11:3] == '0 && io_q.mask[0]) kz_finish(int'(io_h), int'(wd[31:0]), perf[io_h].cycles, perf[io_h].instret);
        end else if (a >= UART_BASE && a < UART_BASE + UART_SIZE) begin
          // 16550 register file (byte registers at offsets 0..7): TX, and a
          // one-byte receive register fed from the testbench (+uart-rx).
          // Interrupts (IER): received data (bit 0) and THR empty (bit 1;
          // TX is instant, so the THR is empty again right after a write:
          // pending after each write and when bit 1 gets set, cleared by an
          // IIR read that reports it).
          for (int b = 0; b < 8; b++) begin
            if (io_q.mask[b]) begin
              logic [2:0] r;
              logic [7:0] v, w;
              logic dlab;
              r = 3'(b);
              w = wd[b*8 +: 8];
              dlab = u_lcr[7];
              v = '0;
              unique case (r)
                3'd0: begin v = dlab ? u_dll : u_rx_d;
                            if (io_q.we) begin if (dlab) u_dll <= w; else begin kz_uart_putc(w); u_thre <= 1'b1; end end
                            else if (!dlab) u_rx_v <= 1'b0; end         // RBR read pops
                3'd1: begin v = dlab ? u_dlm : u_ier;
                            if (io_q.we) begin
                              if (dlab) u_dlm <= w;
                              else begin u_ier <= w & 8'h0F; if (w[1] && !u_ier[1]) u_thre <= 1'b1; end
                            end end
                3'd2: begin                            // IIR (FIFOs enabled): RX data > THR empty > none
                        if (u_ier[0] && u_rx_v)       v = 8'hC4;
                        else if (u_ier[1] && u_thre) begin v = 8'hC2; if (!io_q.we) u_thre <= 1'b0; end
                        else                          v = 8'hC1;
                      end
                3'd3: begin v = u_lcr; if (io_q.we) u_lcr <= w; end
                3'd4: begin v = u_mcr; if (io_q.we) u_mcr <= w & 8'h1F; end
                3'd5: v = {7'h30, u_rx_v};              // LSR: THR empty, TX idle, DR
                3'd6: v = 8'hB0;                       // MSR: DCD, DSR, CTS
                3'd7: begin v = u_scr; if (io_q.we) u_scr <= w; end
                default: ;
              endcase
              rdv[b*8 +: 8] = v;
            end
          end
        end
        io_rd <= rdv;
      end
    end
  end
  // ------------------------------------------------------------------ PLIC
  // SiFive layout: priority 0x0 + 4 id, pending 0x1000, enables 0x2000 +
  // 0x80 ctx, threshold / claim-complete 0x200000 + 0x1000 ctx; context 2h
  // is hart h's M mode, 2h + 1 its S mode.  PL_NS - 1 sources (id 0 is
  // none), 3-bit priorities (0 never interrupts); level-triggered gateways:
  // a source pends while its line is high and it is neither pending nor
  // claimed; claim returns the enabled pending source of highest priority
  // (lowest id on a tie) and clears its pending bit; complete re-arms it.
  // Sources: 1 = UART.
  localparam int PL_NS = 8;
  localparam int PL_NC = 2 * NH;
  logic [2:0]       pl_prio [PL_NS];
  logic [PL_NS-1:0] pl_ip, pl_busy, pl_src;
  logic [PL_NS-1:0] pl_en [PL_NC];
  logic [2:0]       pl_thr [PL_NC];
  logic [63:0]      pl_rd;
  logic [31:0]      pl_off [2];            // offset of the low / high word of the access
  logic             pl_hit;

  assign u_irq  = (u_ier[0] && u_rx_v) || (u_ier[1] && u_thre);
  assign pl_src = {{(PL_NS - 2){1'b0}}, u_irq, 1'b0};

  // the enabled pending source of highest priority of context c (0: none)
  function automatic logic [2:0] pl_best(input int c);
    logic [2:0] best, bp;
    best = '0; bp = '0;
    for (int i = 1; i < PL_NS; i++)
      if (pl_ip[i] && pl_en[c][i] && pl_prio[i] > bp) begin best = 3'(i); bp = pl_prio[i]; end
    return best;
  endfunction

  for (genvar h = 0; h < NH; h++) begin : g_eip
    logic [2:0] bm, bs;
    assign bm = pl_best(2 * h);
    assign bs = pl_best(2 * h + 1);
    assign meip[h] = bm != '0 && pl_prio[bm] > pl_thr[2 * h];
    assign seip[h] = bs != '0 && pl_prio[bs] > pl_thr[2 * h + 1];
  end

  always_comb begin
    logic [63:0] a;
    a = {8'd0, io_q.addr};
    pl_hit = io_gnt && a >= PLIC_BASE && a < PLIC_BASE + PLIC_SIZE;
    pl_rd  = '0;
    for (int l = 0; l < 2; l++) begin
      logic [31:0] o, v;
      int c;
      o = 32'(a - PLIC_BASE) + 32'(4 * l);
      pl_off[l] = o;
      v = '0;
      if (o < 32'h1000) begin
        if (o[11:2] < PL_NS) v = 32'(pl_prio[o[11:2]]);
      end else if (o == 32'h1000) begin
        v = 32'(pl_ip);
      end else if (o >= 32'h2000 && o < 32'h200000) begin
        c = int'((o - 32'h2000) >> 7);
        if (c < PL_NC && o[6:2] == '0) v = 32'(pl_en[c]);
      end else if (o >= 32'h200000) begin
        c = int'((o - 32'h200000) >> 12);
        if (c < PL_NC) begin
          if (o[11:0] == 12'h000) v = 32'(pl_thr[c]);
          if (o[11:0] == 12'h004) v = 32'(pl_best(c));
        end
      end
      pl_rd[32*l +: 32] = v;
    end
  end

  // next state on local copies, every array registered once
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      pl_ip <= '0; pl_busy <= '0;
      for (int i = 0; i < PL_NS; i++) pl_prio[i] <= '0;
      for (int c = 0; c < PL_NC; c++) begin pl_en[c] <= '0; pl_thr[c] <= '0; end
    end else begin
      logic [2:0]       prio [PL_NS];
      logic [PL_NS-1:0] ip, busy;
      logic [PL_NS-1:0] en [PL_NC];
      logic [2:0]       thr [PL_NC];
      prio = pl_prio; ip = pl_ip; busy = pl_busy; en = pl_en; thr = pl_thr;
      if (pl_hit) begin
        for (int l = 0; l < 2; l++) begin
          if (io_q.mask[4 * l]) begin
            logic [31:0] o, w;
            int c;
            o = pl_off[l];
            w = io_q.wdata[32*l +: 32];
            if (o < 32'h1000) begin
              if (io_q.we && o[11:2] < PL_NS && o[11:2] != 0) prio[o[11:2]] = w[2:0];
            end else if (o >= 32'h2000 && o < 32'h200000) begin
              c = int'((o - 32'h2000) >> 7);
              if (io_q.we && c < PL_NC && o[6:2] == '0) en[c] = w[PL_NS-1:0] & ~PL_NS'(1);
            end else if (o >= 32'h200000) begin
              c = int'((o - 32'h200000) >> 12);
              if (c < PL_NC) begin
                if (o[11:0] == 12'h000 && io_q.we) thr[c] = w[2:0];
                if (o[11:0] == 12'h004) begin
                  if (io_q.we) begin                 // complete
                    if (w < PL_NS) busy[w[2:0]] = 1'b0;
                  end else begin                     // claim
                    logic [2:0] id;
                    id = pl_best(c);
                    if (id != '0) begin ip[id] = 1'b0; busy[id] = 1'b1; end
                  end
                end
              end
            end
          end
        end
      end
      // gateways (level-triggered)
      for (int i = 1; i < PL_NS; i++)
        if (pl_src[i] && !ip[i] && !busy[i]) ip[i] = 1'b1;
      pl_prio <= prio; pl_ip <= ip; pl_busy <= busy; pl_en <= en; pl_thr <= thr;
    end
  end
`ifdef KZ_PLIC_TRACE
  longint unsigned ptr_cyc;
  always_ff @(posedge clk) ptr_cyc <= rst_n ? ptr_cyc + 1 : 0;
  always_ff @(posedge clk) if (rst_n && io_gnt) begin
    if ({8'd0, io_q.addr} >= PLIC_BASE && {8'd0, io_q.addr} < PLIC_BASE + PLIC_SIZE)
      $display("%0d PLIC h%0d we=%0d a=%h m=%h wd=%h rd=%h ip=%b busy=%b src=%b", ptr_cyc, io_h, io_q.we,
               io_q.addr, io_q.mask, io_q.wdata, pl_rd, pl_ip, pl_busy, pl_src);
    if ({8'd0, io_q.addr} >= UART_BASE && {8'd0, io_q.addr} < UART_BASE + UART_SIZE && !(io_q.we && io_q.mask[0]))
      $display("%0d UART h%0d we=%0d a=%h m=%h wd=%h ier=%h thre=%0d rxv=%0d", ptr_cyc, io_h, io_q.we,
               io_q.addr, io_q.mask, io_q.wdata, u_ier, u_thre, u_rx_v);
  end
`endif
endmodule
