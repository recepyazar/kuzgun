// ============================================================================
// Simulation SoC: core + memory subsystem (L2 + DRAM model) + CLINT + UART
// (16550 subset) + PLIC stub.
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
  import "DPI-C" function void    kz_finish(input int code);

  line_req_t    ic_req, dc_req;
  line_rsp_t    ic_rsp, dc_rsp;
  io_req_t      io_req;
  io_rsp_t      io_rsp;
  logic         mtip, msip;
  logic         wfi_wait;     // core idles in WFI
  logic         fast_idle;    // +fast-idle: jump mtime to mtimecmp while the core idles
  logic [63:0]  mtime, mtimecmp;
  perf_t        perf;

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


  kz_core u_core (
    .clk, .rst_n, .mem_cfg,
    .ic_req, .ic_rsp, .dc_req, .dc_rsp, .io_req, .io_rsp,
    .mtip, .msip, .meip(1'b0), .seip(1'b0), .mtime,
    .dbg_st_valid, .dbg_st_addr, .dbg_st_data, .dbg_st_mask, .wfi_wait, .perf
  );
  assign perf_cycles       = perf.cycles;
  assign perf_instret      = perf.instret;
  assign perf_cond_br      = perf.cond_br;
  assign perf_cond_misp    = perf.cond_misp;
  assign perf_jalr         = perf.jalr;
  assign perf_jalr_misp    = perf.jalr_misp;
  assign perf_dec_redirect = perf.dec_redirect;

  // ------------------------------------------------------------------ memory
  kz_memsys u_mem (
    .clk, .rst_n, .cfg(mem_cfg), .mem_lat, .mem_ii, .mem_jitter, .mem_stall, .stress_seed,
    .ic_req, .ic_rsp, .dc_req, .dc_rsp
  );

  // ------------------------------------------------------------------ IO
  logic [15:0] rtc_div;
  logic [7:0]  u_dll, u_dlm, u_ier, u_lcr, u_mcr, u_scr;
  logic        u_rx_v;                 // receive holding register full (LSR.DR)
  logic [7:0]  u_rx_d;
  logic [11:0] u_rx_poll;              // ask the testbench for input every 4096 cycles
  logic        io_pend;
  logic [63:0] io_rd;
  logic io_gnt;
  assign io_gnt = io_req.valid && !io_pend;
  assign io_rsp = '{gnt: io_gnt, rvalid: io_pend, rdata: io_rd};
  assign mtip = (mtime >= mtimecmp);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mtime <= '0; mtimecmp <= '1; msip <= 1'b0; rtc_div <= '0; io_pend <= 1'b0; io_rd <= '0;
      u_dll <= '0; u_dlm <= '0; u_ier <= '0; u_lcr <= '0; u_mcr <= '0; u_scr <= '0;
      u_rx_v <= 1'b0; u_rx_d <= '0; u_rx_poll <= '0;
    end else begin
      rtc_div <= rtc_div + 1'b1;
      if (rtc_div == 16'(RTC_DIV - 1)) begin rtc_div <= '0; mtime <= mtime + 1; end
      // simulation speed-up: nothing to do until the next timer interrupt
      // (time only appears to run faster; jumps of at most 1 s, so a
      // disabled timer (mtimecmp = -1) is never jumped to)
      if (fast_idle && wfi_wait && mtimecmp > mtime + 1 && mtimecmp - mtime < 64'd1000000) begin
        mtime <= mtimecmp; rtc_div <= '0;
      end
      io_pend <= io_gnt;
      u_rx_poll <= u_rx_poll + 1'b1;
      if (!u_rx_v && u_rx_poll == '0) begin
        int c;
        c = kz_uart_getc();
        if (c >= 0) begin u_rx_v <= 1'b1; u_rx_d <= 8'(c); end
      end
      if (io_gnt) begin
        logic [63:0] a, wd, rdv;
        logic [63:0] bm;
        a  = {8'd0, io_req.addr};
        for (int b = 0; b < 8; b++) bm[b*8 +: 8] = {8{io_req.mask[b]}};
        wd = io_req.wdata;
        rdv = '0;
        if (a >= CLINT_BASE && a < CLINT_BASE + CLINT_SIZE) begin
          unique case ({a[15:3], 3'b000})
            16'h0000: begin rdv = {63'd0, msip}; if (io_req.we && io_req.mask[0]) msip <= wd[0]; end
            16'h4000: begin rdv = mtimecmp; if (io_req.we) mtimecmp <= (mtimecmp & ~bm) | (wd & bm); end
            16'hBFF8: begin rdv = mtime; if (io_req.we) mtime <= (mtime & ~bm) | (wd & bm); end
            default: ;
          endcase
        end else if (a >= TEST_BASE && a < TEST_BASE + TEST_SIZE) begin
          // sifive,test0: 0x5555 pass/poweroff, (code<<16)|0x3333 fail, 0x7777 reset
          if (io_req.we && a[11:3] == '0 && io_req.mask[0]) kz_finish(int'(wd[31:0]));
        end else if (a >= UART_BASE && a < UART_BASE + UART_SIZE) begin
          // 16550 register file (byte registers at offsets 0..7): TX, and a
          // one-byte receive register fed from the testbench (+uart-rx);
          // no interrupts (consoles poll LSR).
          for (int b = 0; b < 8; b++) begin
            if (io_req.mask[b]) begin
              logic [2:0] r;
              logic [7:0] v, w;
              logic dlab;
              r = 3'(b);
              w = wd[b*8 +: 8];
              dlab = u_lcr[7];
              v = '0;
              unique case (r)
                3'd0: begin v = dlab ? u_dll : u_rx_d;
                            if (io_req.we) begin if (dlab) u_dll <= w; else kz_uart_putc(w); end
                            else if (!dlab) u_rx_v <= 1'b0; end         // RBR read pops
                3'd1: begin v = dlab ? u_dlm : u_ier;
                            if (io_req.we) begin if (dlab) u_dlm <= w; else u_ier <= w & 8'h0F; end end
                3'd2: v = 8'hC1;                       // IIR: FIFOs enabled, no interrupt
                3'd3: begin v = u_lcr; if (io_req.we) u_lcr <= w; end
                3'd4: begin v = u_mcr; if (io_req.we) u_mcr <= w & 8'h1F; end
                3'd5: v = {7'h30, u_rx_v};              // LSR: THR empty, TX idle, DR
                3'd6: v = 8'hB0;                       // MSR: DCD, DSR, CTS
                3'd7: begin v = u_scr; if (io_req.we) u_scr <= w; end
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
endmodule
