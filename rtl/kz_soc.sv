// ============================================================================
// Simulation SoC: core + DRAM model (DPI, fixed latency) + CLINT + UART
// (16550 subset) + PLIC stub.
// ============================================================================
module kz_soc
  import kz_pkg::*;
#(
  parameter int MEM_LAT = 12,
  parameter int RTC_DIV = 64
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

  logic         ic_req, ic_gnt, ic_rvalid;
  logic [55:0]  ic_addr;
  logic [511:0] ic_rdata;
  logic         dc_req, dc_we, dc_gnt, dc_rvalid;
  logic [55:0]  dc_addr;
  logic [511:0] dc_wdata, dc_rdata;
  logic         io_req, io_we, io_gnt, io_rvalid;
  logic [55:0]  io_addr;
  logic [63:0]  io_wdata, io_rdata;
  logic [7:0]   io_mask;
  logic         mtip, msip;
  logic [63:0]  mtime, mtimecmp;
  logic [1:0]   dbg_commit;

  kz_core u_core (
    .clk, .rst_n,
    .ic_req, .ic_addr, .ic_gnt, .ic_rvalid, .ic_rdata,
    .dc_req, .dc_we, .dc_addr, .dc_wdata, .dc_gnt, .dc_rvalid, .dc_rdata,
    .io_req, .io_we, .io_addr, .io_wdata, .io_mask, .io_gnt, .io_rvalid, .io_rdata,
    .mtip, .msip, .meip(1'b0), .seip(1'b0), .mtime,
    .dbg_st_valid, .dbg_st_addr, .dbg_st_data, .dbg_commit,
    .perf_cycles, .perf_instret, .perf_cond_br, .perf_cond_misp, .perf_jalr, .perf_jalr_misp,
    .perf_dec_redirect
  );

  // ------------------------------------------------------------------ DRAM
  typedef enum logic [1:0] { M_IDLE, M_BUSY, M_RESP } mst_e;
  mst_e        mst;
  logic        m_is_d, m_we;
  logic [55:0] m_addr;
  logic [511:0] m_wdata, m_rdata;
  logic [7:0]  m_cnt;
  logic        rr;

  logic pick_d;
  assign pick_d = dc_req && (!ic_req || rr);
  assign ic_gnt = (mst == M_IDLE) && ic_req && !pick_d;
  assign dc_gnt = (mst == M_IDLE) && dc_req && pick_d;
  assign ic_rvalid = (mst == M_RESP) && !m_is_d;
  assign dc_rvalid = (mst == M_RESP) &&  m_is_d;
  assign ic_rdata  = m_rdata;
  assign dc_rdata  = m_rdata;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mst <= M_IDLE; m_is_d <= 0; m_we <= 0; m_addr <= '0; m_wdata <= '0; m_rdata <= '0; m_cnt <= '0; rr <= 0;
    end else begin
      unique case (mst)
        M_IDLE: if (ic_gnt || dc_gnt) begin
          m_is_d  <= dc_gnt;
          m_we    <= dc_gnt && dc_we;
          m_addr  <= dc_gnt ? dc_addr : ic_addr;
          m_wdata <= dc_wdata;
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
  logic        io_pend;
  logic [63:0] io_rd;
  assign io_gnt    = io_req && !io_pend;
  assign io_rvalid = io_pend;
  assign io_rdata  = io_rd;
  assign mtip = (mtime >= mtimecmp);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mtime <= '0; mtimecmp <= '1; msip <= 1'b0; rtc_div <= '0; io_pend <= 1'b0; io_rd <= '0;
    end else begin
      rtc_div <= rtc_div + 1'b1;
      if (rtc_div == 16'(RTC_DIV - 1)) begin rtc_div <= '0; mtime <= mtime + 1; end
      io_pend <= io_gnt;
      if (io_gnt) begin
        logic [63:0] a, wd, rdv;
        logic [63:0] bm;
        a  = {8'd0, io_addr};
        for (int b = 0; b < 8; b++) bm[b*8 +: 8] = {8{io_mask[b]}};
        wd = io_wdata;
        rdv = '0;
        if (a >= CLINT_BASE && a < CLINT_BASE + CLINT_SIZE) begin
          unique case ({a[15:3], 3'b000})
            16'h0000: begin rdv = {63'd0, msip}; if (io_we && io_mask[0]) msip <= wd[0]; end
            16'h4000: begin rdv = mtimecmp; if (io_we) mtimecmp <= (mtimecmp & ~bm) | (wd & bm); end
            16'hBFF8: begin rdv = mtime; if (io_we) mtime <= (mtime & ~bm) | (wd & bm); end
            default: ;
          endcase
        end else if (a >= UART_BASE && a < UART_BASE + UART_SIZE) begin
          // byte registers, reg i at offset i
          for (int b = 0; b < 8; b++) begin
            if (io_mask[b]) begin
              logic [2:0] r;
              r = 3'(a[2:0] + b);
              if (io_we && r == 3'd0) kz_uart_putc(wd[b*8 +: 8]);
              if (r == 3'd5) rdv[b*8 +: 8] = 8'h60;    // LSR: THR empty, TX idle
            end
          end
        end
        io_rd <= rdv;
      end
    end
  end
endmodule
