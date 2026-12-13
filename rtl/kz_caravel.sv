// ============================================================================
// Caravel user-project top (sky130 tape-out, plans/tapeout.md T1): one Kuzgun
// core (built with the configuration of the run, TINY for the chip) with
//   * on-chip program / data SRAM at 0x8000_0000 (MEM_KB, 64-bit words), and
//     a boot RAM of one line at 0x1000 (the reset vector), both loaded over
//     Wishbone by the management SoC before it releases the core
//   * a line-request controller: I$ / D$ refills and writebacks (8 beats of
//     64 bits), Wishbone word accesses in between
//   * CLINT (msip, mtimecmp, mtime; mtime ticks every RTC_DIV cycles,
//     Wishbone-programmable), a 16550-subset UART on GPIO pins (16-byte TX
//     FIFO; a THR write waits while the FIFO is full, so software that does
//     not poll LSR loses nothing; RX with 16x oversampling; interrupt on
//     meip), and the sifive,test0 finisher (status register, done pin)
// Wishbone (Caravel user space, 32-bit):
//   0x3000_0000 + n   program SRAM            (MEM_KB KiB)
//   0x3010_0000 + n   boot RAM                (64 bytes)
//   0x3020_0000       CTRL   bit 0: run (core out of reset)
//   0x3020_0004       STATUS bit 0: finished, [31:1] the finisher's word (bits 31:1)
//   0x3020_0008       RTC_DIV (cycles per mtime tick)
// GPIO: io[16] UART TX, io[17] UART RX, io[18] finished, io[19] running.
// Clock: wb_clk_i for everything (one domain).
// ============================================================================
module kz_caravel
  import kz_pkg::*;
#(
  parameter int MEM_KB      = 64,
  parameter int RTC_DIV_RST = 100
) (
`ifdef USE_POWER_PINS
  inout          vccd1,
  inout          vssd1,
`endif
  input  logic         wb_clk_i,
  input  logic         wb_rst_i,
  input  logic         wbs_stb_i,
  input  logic         wbs_cyc_i,
  input  logic         wbs_we_i,
  input  logic [3:0]   wbs_sel_i,
  input  logic [31:0]  wbs_dat_i,
  input  logic [31:0]  wbs_adr_i,
  output logic         wbs_ack_o,
  output logic [31:0]  wbs_dat_o,
  input  logic [127:0] la_data_in,
  output logic [127:0] la_data_out,
  input  logic [127:0] la_oenb,
  input  logic [37:0]  io_in,
  output logic [37:0]  io_out,
  output logic [37:0]  io_oeb,
  input  logic         user_clock2,
  output logic [2:0]   user_irq
);
  localparam int MW  = $clog2(MEM_KB * 1024 / 8);     // SRAM word address bits (MEM_KB: a multiple of 4)
  localparam logic [63:0] MEM_BASE = 64'h8000_0000;
  logic clk, rst_n;
  assign clk   = wb_clk_i;
  assign rst_n = !wb_rst_i;

  // ------------------------------------------------------------------ control
  logic        run, done;
  logic [31:0] done_word;       // the finisher's last write
  logic [15:0] rtc_div_r;
  logic        core_rst_n;
  assign core_rst_n = rst_n && run;

  // ------------------------------------------------------------------ core
  mem_cfg_t    mem_cfg;
  line_req_t   ic_req, dc_req;
  line_rsp_t   ic_rsp, dc_rsp;
  io_req_t     io_req;
  io_rsp_t     io_rsp;
  logic        mtip, msip, meip;
  logic [63:0] mtime, mtimecmp;
  // simulation-only views (store trace, counters): unconnected on the chip
  logic        dbg_st_valid;
  logic [55:0] dbg_st_addr;
  logic [63:0] dbg_st_data;
  logic [7:0]  dbg_st_mask;
  logic        wfi_wait;
  perf_t       perf;
  always_comb begin
    mem_cfg = '0;
    mem_cfg.pf_dist = 4'd8;
  end
  kz_core u_core (
    .clk, .rst_n(core_rst_n), .mem_cfg, .ic_req, .ic_rsp, .dc_req, .dc_rsp, .io_req, .io_rsp,
    .mtip, .msip, .meip, .seip(1'b0), .mtime, .hartid('0),
    .dc_a(), .dc_a_rdy(1'b0), .dc_b('0), .dc_b_rdy(), .dc_c(), .dc_c_rdy(1'b0), .dc_d('0), .dc_d_rdy(),
    .dc_e(), .dc_e_rdy(1'b0),
    .dbg_st_valid, .dbg_st_addr, .dbg_st_data, .dbg_st_mask, .wfi_wait, .perf
  );

  // ------------------------------------------------------------------ memory
  logic          m_en, m_we;
  logic [MW-1:0] m_addr;
  logic [63:0]   m_wdata, m_rdata;
  logic [7:0]    m_wmask;
  // MEM_KB / 4 pairs of sky130_sram_2kbyte_1rw1r_32x512_8 macros (512 x 32
  // bits each): a pair holds 512 64-bit words, low and high half; the word
  // address picks the pair (upper bits) and the row (lower 9 bits).  Only
  // port 0 is used.  The macro's output is valid in the cycle after the read
  // only, which is when the controller takes it.
  localparam int NP  = MEM_KB / 4;
  localparam int PW  = (NP > 1) ? $clog2(NP) : 1;
  logic [31:0] mp_lo [NP], mp_hi [NP];
  logic [PW-1:0] m_pair_q;                     // pair of last cycle's read
  for (genvar p = 0; p < NP; p++) begin : g_mem
    logic sel;
    assign sel = m_en && (NP == 1 || int'(m_addr[MW-1:9]) == p);
    sky130_sram_2kbyte_1rw1r_32x512_8 u_lo (
`ifdef USE_POWER_PINS
      .vccd1, .vssd1,
`endif
      .clk0(clk), .csb0(!sel), .web0(!m_we), .wmask0(m_wmask[3:0]), .addr0(m_addr[8:0]),
      .din0(m_wdata[31:0]), .dout0(mp_lo[p]), .clk1(clk), .csb1(1'b1), .addr1('0), .dout1()
    );
    sky130_sram_2kbyte_1rw1r_32x512_8 u_hi (
`ifdef USE_POWER_PINS
      .vccd1, .vssd1,
`endif
      .clk0(clk), .csb0(!sel), .web0(!m_we), .wmask0(m_wmask[7:4]), .addr0(m_addr[8:0]),
      .din0(m_wdata[63:32]), .dout0(mp_hi[p]), .clk1(clk), .csb1(1'b1), .addr1('0), .dout1()
    );
  end
  always_ff @(posedge clk) if (m_en) m_pair_q <= (NP > 1) ? PW'(m_addr[MW-1:9]) : '0;
  always_comb begin
    m_rdata = '0;
    for (int p = 0; p < NP; p++) if (PW'(p) == m_pair_q) m_rdata = {mp_hi[p], mp_lo[p]};
  end
  logic [63:0] boot [8];                 // boot RAM: the line at 0x1000

  // Wishbone request decode
  logic        wb_req, wb_mem, wb_boot, wb_reg;
  assign wb_req  = wbs_stb_i && wbs_cyc_i && !wbs_ack_o;
  assign wb_mem  = wbs_adr_i[27:20] == 8'h00;
  assign wb_boot = wbs_adr_i[27:20] == 8'h01;
  assign wb_reg  = wbs_adr_i[27:20] == 8'h02;

  // line controller
  typedef enum logic [2:0] { M_IDLE, M_RD, M_RSP, M_WR, M_WBR } ms_e;
  ms_e              ms;
  logic             mc_dc;               // the line request is the D$'s
  logic [MID_W-1:0] mc_id;
  logic [55:0]      mc_addr;
  logic [511:0]     mc_line;
  logic [3:0]       mc_k;                // beat
  logic             mc_sram;             // the line is in the SRAM
  logic             mc_take_dc, mc_take_ic, mc_take_wb;
  function automatic logic in_sram(input logic [55:0] a);
    return {8'd0, a} >= MEM_BASE && {8'd0, a} < MEM_BASE + 64'(MEM_KB * 1024);
  endfunction
  function automatic logic in_boot(input logic [55:0] a);
    return a[55:6] == 50'(64'h1000 >> 6);
  endfunction
  always_comb begin
    mc_take_wb = 1'b0; mc_take_dc = 1'b0; mc_take_ic = 1'b0;
    if (ms == M_IDLE) begin
      if (wb_req && wb_mem)  mc_take_wb = 1'b1;
      else if (dc_req.valid) mc_take_dc = 1'b1;
      else if (ic_req.valid) mc_take_ic = 1'b1;
    end
  end
  always_comb begin
    ic_rsp = '0; dc_rsp = '0;
    ic_rsp.gnt = mc_take_ic;
    dc_rsp.gnt = mc_take_dc;
    if (ms == M_RSP) begin
      if (mc_dc) begin dc_rsp.rvalid = 1'b1; dc_rsp.rid = mc_id; dc_rsp.rdata = mc_line; end
      else       begin ic_rsp.rvalid = 1'b1; ic_rsp.rid = mc_id; ic_rsp.rdata = mc_line; end
    end
  end
  // SRAM port
  always_comb begin
    line_req_t r;
    r = mc_take_dc ? dc_req : ic_req;
    m_en = 1'b0; m_we = 1'b0; m_addr = '0; m_wdata = '0; m_wmask = '0;
    if (mc_take_wb) begin
      m_en = 1'b1; m_we = wbs_we_i; m_addr = MW'(wbs_adr_i[31:3]);
      m_wdata = {wbs_dat_i, wbs_dat_i};
      m_wmask = wbs_adr_i[2] ? {wbs_sel_i, 4'b0} : {4'b0, wbs_sel_i};
    end else if ((mc_take_dc || mc_take_ic) && in_sram(r.addr)) begin
      // first beat right away (a read: beat 0; a write: beat 0 written)
      m_en = 1'b1; m_we = r.we; m_addr = MW'({r.addr[55:6], 3'd0});
      m_wdata = r.wdata[63:0]; m_wmask = '1;
    end else if ((ms == M_RD || ms == M_WR) && mc_sram && mc_k < 4'd8) begin
      m_en = 1'b1; m_we = ms == M_WR; m_addr = MW'({mc_addr[55:6], mc_k[2:0]});
      m_wdata = mc_line[64 * mc_k[2:0] +: 64]; m_wmask = '1;
    end
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ms <= M_IDLE; mc_dc <= 1'b0; mc_id <= '0; mc_addr <= '0; mc_k <= '0; mc_sram <= 1'b0;
    end else begin
      unique case (ms)
        M_IDLE: begin
          if (mc_take_wb) ms <= M_WBR;
          else if (mc_take_dc || mc_take_ic) begin
            line_req_t r;
            r = mc_take_dc ? dc_req : ic_req;
            mc_dc <= mc_take_dc; mc_id <= r.id; mc_addr <= r.addr; mc_sram <= in_sram(r.addr);
            mc_line <= r.wdata; mc_k <= 4'd1;
            if (r.we) ms <= in_sram(r.addr) ? M_WR : M_IDLE;       // writes outside the SRAM: dropped
            else if (in_sram(r.addr)) ms <= M_RD;
            else begin
              ms <= M_RSP;                                         // boot RAM or nothing (zeros)
              for (int k = 0; k < 8; k++) mc_line[64*k +: 64] <= in_boot(r.addr) ? boot[k] : 64'd0;
            end
          end
        end
        M_RD: begin                        // beat k - 1 arrives while beat k is read
          mc_line[64 * (mc_k - 4'd1) +: 64] <= m_rdata;
          mc_k <= mc_k + 4'd1;
          if (mc_k == 4'd8) ms <= M_RSP;
        end
        M_WR: begin
          mc_k <= mc_k + 4'd1;
          if (mc_k == 4'd7) ms <= M_IDLE;
        end
        M_RSP: ms <= M_IDLE;
        M_WBR: ms <= M_IDLE;               // Wishbone word: data next cycle
        default: ms <= M_IDLE;
      endcase
    end
  end

  // Wishbone: memory words ack after the SRAM access, the rest at once
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      wbs_ack_o <= 1'b0; wbs_dat_o <= '0; run <= 1'b0; rtc_div_r <= 16'(RTC_DIV_RST);
    end else begin
      wbs_ack_o <= 1'b0;
      if (ms == M_WBR) begin
        wbs_ack_o <= 1'b1;
        wbs_dat_o <= wbs_adr_i[2] ? m_rdata[63:32] : m_rdata[31:0];
      end else if (wb_req && !wb_mem) begin
        wbs_ack_o <= 1'b1;
        wbs_dat_o <= '0;
        if (wb_boot) begin
          logic [63:0] v;
          v = boot[wbs_adr_i[5:3]];
          wbs_dat_o <= wbs_adr_i[2] ? v[63:32] : v[31:0];
        end else if (wb_reg) begin
          unique case (wbs_adr_i[3:2])
            2'd0: begin wbs_dat_o <= {31'd0, run}; if (wbs_we_i && wbs_sel_i[0]) run <= wbs_dat_i[0]; end
            2'd1: wbs_dat_o <= {done_word[31:1], done};
            2'd2: begin wbs_dat_o <= {16'd0, rtc_div_r}; if (wbs_we_i) rtc_div_r <= wbs_dat_i[15:0]; end
            default: ;
          endcase
        end
      end
    end
  end

  // boot RAM writes (own block, no reset: Verilator 5.028 can lose indexed
  // writes next to a reset loop)
  always_ff @(posedge clk)
    if (rst_n && wb_req && wb_boot && wbs_we_i) begin
      logic [63:0] m;
      m = '0;
      for (int b = 0; b < 4; b++) m[(wbs_adr_i[2] ? 32 : 0) + 8 * b +: 8] = {8{wbs_sel_i[b]}};
      boot[wbs_adr_i[5:3]] <= (boot[wbs_adr_i[5:3]] & ~m) | ({wbs_dat_i, wbs_dat_i} & m);
    end

  // ------------------------------------------------------------------ IO: CLINT, UART, finisher
  logic [15:0] rtc_cnt;
  logic        io_pend;
  logic [63:0] io_rd;
  // UART
  logic [7:0]  u_dll, u_dlm, u_ier, u_lcr, u_mcr, u_scr;
  logic [7:0]  tx_fifo [16];
  logic [3:0]  tx_rd, tx_wr;
  logic [4:0]  tx_n;
  logic [9:0]  tx_sh;                    // {stop, data, start}, LSB first
  logic [3:0]  tx_bits;                  // bits left in the shifter
  logic [19:0] tx_cnt;                   // cycles left in the bit
  logic        tx_line;
  logic        u_thre;                   // THR-empty interrupt pending
  logic [15:0] u_div;
  assign u_div = ({u_dlm, u_dll} == 16'd0) ? 16'd1 : {u_dlm, u_dll};
  logic        rx_sync1, rx_sync2, rx_busy;
  logic [19:0] rx_cnt;
  logic [3:0]  rx_bit;
  logic [7:0]  rx_sh, rx_data;
  logic        rx_v;
  logic        thr_full;
  assign thr_full = tx_n == 5'd16;
  logic        io_thr_wr;                // this IO access writes the THR
  assign io_thr_wr = io_req.valid && io_req.we && {8'd0, io_req.addr} >= UART_BASE &&
                     {8'd0, io_req.addr} < UART_BASE + UART_SIZE && io_req.mask[0] && !u_lcr[7];
  assign io_rsp.gnt    = io_req.valid && !io_pend && !(io_thr_wr && thr_full);
  assign io_rsp.rvalid = io_pend;
  assign io_rsp.rdata  = io_rd;
  assign mtip = mtime >= mtimecmp;
  assign meip = (u_ier[0] && rx_v) || (u_ier[1] && u_thre);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mtime <= '0; mtimecmp <= '1; msip <= 1'b0; rtc_cnt <= '0; io_pend <= 1'b0; io_rd <= '0;
      done <= 1'b0; done_word <= '0;
      u_dll <= 8'd1; u_dlm <= '0; u_ier <= '0; u_lcr <= '0; u_mcr <= '0; u_scr <= '0; u_thre <= 1'b0;
      tx_rd <= '0; tx_wr <= '0; tx_n <= '0; tx_sh <= '1; tx_bits <= '0; tx_cnt <= '0; tx_line <= 1'b1;
      rx_sync1 <= 1'b1; rx_sync2 <= 1'b1; rx_busy <= 1'b0; rx_cnt <= '0; rx_bit <= '0; rx_sh <= '0;
      rx_data <= '0; rx_v <= 1'b0;
    end else begin
      logic        push;
      logic [7:0]  pushd;
      logic        pop;
      push = 1'b0; pushd = '0; pop = 1'b0;
      // mtime
      if (core_rst_n) begin
        rtc_cnt <= rtc_cnt + 1'b1;
        if (rtc_cnt + 1'b1 >= rtc_div_r) begin rtc_cnt <= '0; mtime <= mtime + 1; end
      end
      // TX shifter: 16 clocks of the divisor per bit
      if (tx_bits != 0) begin
        if (tx_cnt == 0) begin
          tx_sh <= {1'b1, tx_sh[9:1]};
          tx_line <= tx_sh[1];
          tx_bits <= tx_bits - 1'b1;
          tx_cnt <= 20'({u_div, 4'd0}) - 1'b1;
          if (tx_bits == 4'd1) tx_line <= 1'b1;
        end else tx_cnt <= tx_cnt - 1'b1;
      end else if (tx_n != 0) begin
        tx_sh <= {1'b1, tx_fifo[tx_rd], 1'b0};
        tx_line <= 1'b0;                  // start bit
        tx_bits <= 4'd10;
        tx_cnt <= 20'({u_div, 4'd0}) - 1'b1;
        tx_rd <= tx_rd + 1'b1;
        pop = 1'b1;
      end
      // RX: start bit, then sample in the middle of each bit
      rx_sync1 <= io_in[17]; rx_sync2 <= rx_sync1;
      if (!rx_busy) begin
        if (!rx_sync2) begin rx_busy <= 1'b1; rx_bit <= '0; rx_cnt <= 20'({u_div, 3'd0}); end   // half a bit
      end else if (rx_cnt == 0) begin
        rx_cnt <= 20'({u_div, 4'd0}) - 1'b1;
        rx_bit <= rx_bit + 1'b1;
        if (rx_bit == 4'd0 && rx_sync2) rx_busy <= 1'b0;              // false start
        else if (rx_bit >= 4'd1 && rx_bit <= 4'd8) rx_sh <= {rx_sync2, rx_sh[7:1]};
        else if (rx_bit == 4'd9) begin rx_busy <= 1'b0; rx_data <= rx_sh; rx_v <= 1'b1; end
      end else rx_cnt <= rx_cnt - 1'b1;
      // core IO accesses
      io_pend <= io_rsp.gnt;
      if (io_rsp.gnt) begin
        logic [63:0] a, wd, rdv, bm;
        a = {8'd0, io_req.addr}; wd = io_req.wdata; rdv = '0;
        for (int b = 0; b < 8; b++) bm[8*b +: 8] = {8{io_req.mask[b]}};
        if (a >= CLINT_BASE && a < CLINT_BASE + CLINT_SIZE) begin
          if (a[15:3] == '0) begin
            rdv[0] = msip; if (io_req.we && io_req.mask[0]) msip <= wd[0];
          end else if (a[15:3] == 13'h0800) begin
            rdv = mtimecmp; if (io_req.we) mtimecmp <= (mtimecmp & ~bm) | (wd & bm);
          end else if ({a[15:3], 3'b000} == 16'hBFF8) begin
            rdv = mtime; if (io_req.we) mtime <= (mtime & ~bm) | (wd & bm);
          end
        end else if (a >= TEST_BASE && a < TEST_BASE + TEST_SIZE) begin
          if (io_req.we && a[11:3] == '0 && io_req.mask[0]) begin done <= 1'b1; done_word <= wd[31:0]; end
        end else if (a >= UART_BASE && a < UART_BASE + UART_SIZE) begin
          for (int b = 0; b < 8; b++) if (io_req.mask[b]) begin
            logic [7:0] v, w;
            v = '0; w = wd[8*b +: 8];
            unique case (3'(b))
              3'd0: begin v = u_lcr[7] ? u_dll : rx_data;
                          if (io_req.we) begin if (u_lcr[7]) u_dll <= w; else begin push = 1'b1; pushd = w; end end
                          else if (!u_lcr[7]) rx_v <= 1'b0; end
              3'd1: begin v = u_lcr[7] ? u_dlm : u_ier;
                          if (io_req.we) begin
                            if (u_lcr[7]) u_dlm <= w;
                            else begin u_ier <= w & 8'h0F; if (w[1] && !u_ier[1]) u_thre <= 1'b1; end
                          end end
              3'd2: begin
                      if (u_ier[0] && rx_v)        v = 8'hC4;
                      else if (u_ier[1] && u_thre) begin v = 8'hC2; if (!io_req.we) u_thre <= 1'b0; end
                      else                         v = 8'hC1;
                    end
              3'd3: begin v = u_lcr; if (io_req.we) u_lcr <= w; end
              3'd4: begin v = u_mcr; if (io_req.we) u_mcr <= w & 8'h1F; end
              3'd5: v = {1'b0, tx_n == 0 && tx_bits == 0, !thr_full && tx_n == 0, 4'b0, rx_v};  // TEMT, THRE, DR
              3'd6: v = 8'hB0;
              3'd7: begin v = u_scr; if (io_req.we) u_scr <= w; end
              default: ;
            endcase
            rdv[8*b +: 8] = v;
          end
        end
        io_rd <= rdv;
      end
      if (push) begin tx_fifo[tx_wr] <= pushd; tx_wr <= tx_wr + 1'b1; end
      tx_n <= tx_n + {4'd0, push} - {4'd0, pop};
      if (push && tx_n == 0 && !pop) u_thre <= 1'b0;
      if (pop && tx_n == 5'd1 && !push) u_thre <= 1'b1;      // FIFO drained
    end
  end

  // ------------------------------------------------------------------ pins
  always_comb begin
    io_out = '0; io_oeb = '1;
    io_out[16] = tx_line;   io_oeb[16] = 1'b0;
    io_oeb[17] = 1'b1;                                       // RX input
    io_out[18] = done;      io_oeb[18] = 1'b0;
    io_out[19] = run;       io_oeb[19] = 1'b0;
    la_data_out = '0;
    la_data_out[63:0]   = mtime;
    la_data_out[64]     = run;
    la_data_out[65]     = done;
    la_data_out[97:66]  = done_word;
    user_irq = '0;
  end
endmodule
