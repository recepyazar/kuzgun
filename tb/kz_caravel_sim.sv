// ============================================================================
// Simulation top for kz_caravel (make sim-caravel): the same ports as kz_soc,
// so tb/tb_main.cpp (ELF loading, +cosim lock-step, tohost, statistics)
// runs unchanged.  It plays the management SoC:
//   1. copies the boot ROM line (0x1000) and the program memory
//      (0x8000_0000, MEM_KB) from the testbench's memory image (kz_mem_read)
//      into the chip over Wishbone, word by word
//   2. sets CTRL.run: the core leaves reset at the boot ROM
// and watches the pins: the UART TX line is decoded at the programmed
// divisor and printed (kz_uart_putc); the finisher ends the run (kz_finish).
// The store trace and the counters are taken from inside the chip.
// ============================================================================
`ifndef KZ_CV_MEM_KB
`define KZ_CV_MEM_KB 256     // the bare-metal runtime puts the stack 128 KiB past _end
`endif
module kz_caravel_sim
  import kz_pkg::*;
#(
  parameter int MEM_KB = `KZ_CV_MEM_KB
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
  import "DPI-C" function longint kz_mem_read(input longint addr);
  import "DPI-C" function void    kz_uart_putc(input byte c);
  import "DPI-C" function int     kz_uart_getc();          // -1: no input (+uart-rx)
  import "DPI-C" function void    kz_finish(input int hart, input int code, input longint cycles,
                                            input longint instret);
  import "DPI-C" function void    kz_trace_store(input int hart, input longint addr, input longint data,
                                                 input byte mask);
  import "DPI-C" function void kz_cfg_isa(input longint misa, input int zba, input int zbb, input int zbs);
  import "DPI-C" function void kz_cfg_harts(input int n);
  import "DPI-C" function void kz_cfg_pmp(input int n);
  initial begin
    kz_cfg_isa(MISA_IMPL, int'(HAS_ZBA), int'(HAS_ZBB), int'(HAS_ZBS));
    kz_cfg_harts(1);
    kz_cfg_pmp(PMP_N);
  end

  logic         stb, we, ack;
  logic [3:0]   sel;
  logic [31:0]  adr, wdat, rdat;
  logic [127:0] la_out;
  logic [37:0]  io_in, io_out, io_oeb;
  logic [2:0]   irq;
  kz_caravel #(.MEM_KB(MEM_KB)) u_dut (
    .wb_clk_i(clk), .wb_rst_i(!rst_n), .wbs_stb_i(stb), .wbs_cyc_i(stb), .wbs_we_i(we),
    .wbs_sel_i(sel), .wbs_dat_i(wdat), .wbs_adr_i(adr), .wbs_ack_o(ack), .wbs_dat_o(rdat),
    .la_data_in('0), .la_data_out(la_out), .la_oenb('1),
    .io_in, .io_out, .io_oeb, .user_clock2(1'b0), .user_irq(irq)
  );
  logic rx_line;                          // UART RX pin, driven by the serialiser below
  assign io_in = 38'(rx_line) << 17;

  // ------------------------------------------------------------------ loader (Wishbone master)
  localparam int NW = MEM_KB * 1024 / 4;
  typedef enum logic [1:0] { L_BOOT, L_MEM, L_RUN, L_DONE } ls_e;
  ls_e         ls;
  int unsigned li;                        // word index
  logic        busy;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ls <= L_BOOT; li <= 0; stb <= 1'b0; we <= 1'b0; sel <= '0; adr <= '0; wdat <= '0; busy <= 1'b0;
    end else if (busy) begin
      if (ack) begin busy <= 1'b0; stb <= 1'b0; end
    end else begin
      unique case (ls)
        L_BOOT: begin
          logic [63:0] d;
          d = 64'(kz_mem_read(64'h1000 + 64'((li / 2) * 8)));
          stb <= 1'b1; we <= 1'b1; sel <= '1; busy <= 1'b1;
          adr <= 32'h3010_0000 + 32'(li * 4); wdat <= li[0] ? d[63:32] : d[31:0];
          li <= li + 1;
          if (li == 15) begin ls <= L_MEM; li <= 0; end
        end
        L_MEM: begin
          logic [63:0] d;
          d = 64'(kz_mem_read(64'h8000_0000 + 64'((li / 2) * 8)));
          stb <= 1'b1; we <= 1'b1; sel <= '1; busy <= 1'b1;
          adr <= 32'h3000_0000 + 32'(li * 4); wdat <= li[0] ? d[63:32] : d[31:0];
          li <= li + 1;
          if (li == NW - 1) ls <= L_RUN;
        end
        L_RUN: begin
          stb <= 1'b1; we <= 1'b1; sel <= '1; busy <= 1'b1;
          adr <= 32'h3020_0000; wdat <= 32'd1;
          ls <= L_DONE;
        end
        default: ;
      endcase
    end
  end

  // ------------------------------------------------------------------ UART TX decoder
  logic        tx_prev, rx_busy;
  int unsigned rx_cnt, rx_bit;
  logic [7:0]  rx_sh;
  int unsigned bitc;
  assign bitc = 16 * int'(u_dut.u_div);
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      tx_prev <= 1'b1; rx_busy <= 1'b0; rx_cnt <= 0; rx_bit <= 0; rx_sh <= '0;
    end else begin
      tx_prev <= io_out[16];
      if (!rx_busy) begin
        if (tx_prev && !io_out[16]) begin rx_busy <= 1'b1; rx_bit <= 0; rx_cnt <= bitc + bitc / 2 - 1; end
      end else if (rx_cnt == 0) begin
        rx_sh <= {io_out[16], rx_sh[7:1]};
        rx_bit <= rx_bit + 1;
        rx_cnt <= bitc - 1;
        if (rx_bit == 7) begin rx_busy <= 1'b0; kz_uart_putc({io_out[16], rx_sh[7:1]}); end
      end else rx_cnt <= rx_cnt - 1;
    end
  end

  // ------------------------------------------------------------------ UART RX serialiser (+uart-rx)
  // asks the testbench for a character every 4096 cycles while idle and
  // sends it on the RX pin: start bit, 8 data bits (LSB first), stop bit
  logic [11:0] sp_poll;
  logic [9:0]  sp_sh;
  int unsigned sp_bits, sp_cnt;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rx_line <= 1'b1; sp_poll <= '0; sp_sh <= '1; sp_bits <= 0; sp_cnt <= 0;
    end else if (sp_bits != 0) begin
      if (sp_cnt == 0) begin
        sp_sh <= {1'b1, sp_sh[9:1]}; rx_line <= sp_sh[1]; sp_bits <= sp_bits - 1; sp_cnt <= bitc - 1;
        if (sp_bits == 1) rx_line <= 1'b1;
      end else sp_cnt <= sp_cnt - 1;
    end else begin
      sp_poll <= sp_poll + 1'b1;
      if (sp_poll == '0 && ls == L_DONE) begin
        int c;
        c = kz_uart_getc();
        if (c >= 0) begin sp_sh <= {1'b1, 8'(c), 1'b0}; rx_line <= 1'b0; sp_bits <= 10; sp_cnt <= bitc - 1; end
      end
    end
  end

  // ------------------------------------------------------------------ finisher, store trace, counters
  logic done_q;
  always_ff @(posedge clk) begin
    done_q <= rst_n && u_dut.done;
    if (rst_n && u_dut.done && !done_q)
      kz_finish(0, int'(u_dut.done_word), u_dut.perf.cycles, u_dut.perf.instret);
    if (rst_n && u_dut.dbg_st_valid && u_dut.dbg_st_mask != '0)
      kz_trace_store(0, 64'(u_dut.dbg_st_addr), u_dut.dbg_st_data, u_dut.dbg_st_mask);
  end
  assign dbg_st_valid      = u_dut.dbg_st_valid;
  assign dbg_st_addr       = u_dut.dbg_st_addr;
  assign dbg_st_data       = u_dut.dbg_st_data;
  assign dbg_st_mask       = u_dut.dbg_st_mask;
  assign perf_cycles       = u_dut.perf.cycles;
  assign perf_instret      = u_dut.perf.instret;
  assign perf_cond_br      = u_dut.perf.cond_br;
  assign perf_cond_misp    = u_dut.perf.cond_misp;
  assign perf_jalr         = u_dut.perf.jalr;
  assign perf_jalr_misp    = u_dut.perf.jalr_misp;
  assign perf_dec_redirect = u_dut.perf.dec_redirect;
endmodule
