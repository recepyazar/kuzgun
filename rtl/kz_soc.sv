// ============================================================================
// Simulation SoC: core + DRAM model (DPI, fixed latency) + CLINT + UART
// (16550 subset) + PLIC stub.
// ============================================================================
module kz_soc
  import kz_pkg::*;
#(
  parameter int MEM_LAT = 12,
  parameter int RTC_DIV = 100      // cycles per mtime tick (100 MHz core, 1 MHz timebase)
) (
  input  logic        clk,
  input  logic        rst_n,
  output logic        dbg_st_valid,
  output logic [55:0] dbg_st_addr,
  output logic [63:0] dbg_st_data,
  output logic [63:0] perf_cycles,
  output logic [63:0] perf_instret,
  output logic [63:0] perf_cond_br,
  output logic [63:0] perf_cond_misp,
  output logic [63:0] perf_jalr,
  output logic [63:0] perf_jalr_misp,
  output logic [63:0] perf_dec_redirect
);
  import "DPI-C" function longint kz_mem_read(input longint addr);
  import "DPI-C" function void    kz_mem_write(input longint addr, input longint data, input byte mask);
  import "DPI-C" function void    kz_uart_putc(input byte c);
  import "DPI-C" function void    kz_finish(input int code);

  line_req_t    ic_req, dc_req;
  line_rsp_t    ic_rsp, dc_rsp;
  io_req_t      io_req;
  io_rsp_t      io_rsp;
  logic         mtip, msip;
  logic [63:0]  mtime, mtimecmp;
  perf_t        perf;

  kz_core u_core (
    .clk, .rst_n,
    .ic_req, .ic_rsp, .dc_req, .dc_rsp, .io_req, .io_rsp,
    .mtip, .msip, .meip(1'b0), .seip(1'b0), .mtime,
    .dbg_st_valid, .dbg_st_addr, .dbg_st_data, .perf
  );
  assign perf_cycles       = perf.cycles;
  assign perf_instret      = perf.instret;
  assign perf_cond_br      = perf.cond_br;
  assign perf_cond_misp    = perf.cond_misp;
  assign perf_jalr         = perf.jalr;
  assign perf_jalr_misp    = perf.jalr_misp;
  assign perf_dec_redirect = perf.dec_redirect;

  // ------------------------------------------------------------------ DRAM
  typedef enum logic [1:0] { M_IDLE, M_BUSY, M_RESP } mst_e;
  mst_e        mst;
  logic        m_is_d, m_we;
  logic [55:0] m_addr;
  logic [511:0] m_wdata, m_rdata;
  logic [7:0]  m_cnt;
  logic        rr;

  logic pick_d, ic_gnt, dc_gnt;
  assign pick_d = dc_req.valid && (!ic_req.valid || rr);
  assign ic_gnt = (mst == M_IDLE) && ic_req.valid && !pick_d;
  assign dc_gnt = (mst == M_IDLE) && dc_req.valid && pick_d;
  assign ic_rsp = '{gnt: ic_gnt, rvalid: (mst == M_RESP) && !m_is_d, rdata: m_rdata};
  assign dc_rsp = '{gnt: dc_gnt, rvalid: (mst == M_RESP) &&  m_is_d, rdata: m_rdata};

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mst <= M_IDLE; m_is_d <= 0; m_we <= 0; m_addr <= '0; m_wdata <= '0; m_rdata <= '0; m_cnt <= '0; rr <= 0;
    end else begin
      unique case (mst)
        M_IDLE: if (ic_gnt || dc_gnt) begin
          m_is_d  <= dc_gnt;
          m_we    <= dc_gnt && dc_req.we;
          m_addr  <= dc_gnt ? dc_req.addr : ic_req.addr;
          m_wdata <= dc_req.wdata;
          m_cnt   <= 8'(MEM_LAT);
          rr      <= !dc_gnt;
          mst     <= M_BUSY;
        end
        M_BUSY: begin
          if (m_cnt == 0) begin
            for (int i = 0; i < 8; i++) begin
              logic [63:0] a;
              a = {8'd0, m_addr[55:6], 6'd0} + 64'(i * 8);
              if (m_we) kz_mem_write(a, m_wdata[i*64 +: 64], 8'hFF);
              else      m_rdata[i*64 +: 64] <= kz_mem_read(a);
            end
            mst <= M_RESP;
          end else m_cnt <= m_cnt - 1'b1;
        end
        M_RESP: mst <= M_IDLE;
        default: mst <= M_IDLE;
      endcase
    end
  end

  // ------------------------------------------------------------------ IO
  logic [15:0] rtc_div;
  logic [7:0]  u_dll, u_dlm, u_ier, u_lcr, u_mcr, u_scr;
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
    end else begin
      rtc_div <= rtc_div + 1'b1;
      if (rtc_div == 16'(RTC_DIV - 1)) begin rtc_div <= '0; mtime <= mtime + 1; end
      io_pend <= io_gnt;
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
          // 16550 register file (byte registers at offsets 0..7); TX only,
          // RX FIFO always empty, no interrupts pending.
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
                3'd0: begin v = dlab ? u_dll : 8'h00;
                            if (io_req.we) begin if (dlab) u_dll <= w; else kz_uart_putc(w); end end
                3'd1: begin v = dlab ? u_dlm : u_ier;
                            if (io_req.we) begin if (dlab) u_dlm <= w; else u_ier <= w & 8'h0F; end end
                3'd2: v = 8'hC1;                       // IIR: FIFOs enabled, no interrupt
                3'd3: begin v = u_lcr; if (io_req.we) u_lcr <= w; end
                3'd4: begin v = u_mcr; if (io_req.we) u_mcr <= w & 8'h1F; end
                3'd5: v = 8'h60;                       // LSR: THR empty, TX idle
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
