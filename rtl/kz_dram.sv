// ============================================================================
// DRAM model (simulation): fixed latency, bandwidth limited, pipelined.
//   * accepts one line request every `ii` cycles (bandwidth = 64 B / ii)
//   * requests are applied to the backing store (DPI) in acceptance order
//   * a read returns its line `lat` cycles after acceptance, in order;
//     writes are posted
// `lat` and `ii` are run-time inputs (simulator plusargs +mem-lat / +mem-ii).
// Stress knobs (verification only, all off by default):
//   * `jitter`: every read gets 0..jitter extra cycles (responses stay in
//     order: a read is never ready before the one ahead of it)
//   * `stall`:  a request is refused (no gnt) with probability stall/128
//   * `seed`:   seed of the xorshift generator behind both, so a run repeats
// ============================================================================
module kz_dram
  import kz_pkg::*;
#(
  parameter int QD = 64                 // max reads in flight
) (
  input  logic        clk,
  input  logic        rst_n,
  input  logic [15:0] lat,              // accept -> response, >= 1
  input  logic [7:0]  ii,               // cycles per accepted request, >= 1
  input  logic [7:0]  jitter,           // extra read latency 0..jitter (stress)
  input  logic [6:0]  stall,            // gnt refused with probability stall/128 (stress)
  input  logic [31:0] seed,
  input  line_req_t   req,
  output line_rsp_t   rsp
);
  import "DPI-C" function longint kz_mem_read(input longint addr);
  import "DPI-C" function void    kz_mem_write(input longint addr, input longint data, input byte mask);
`ifdef KZ_TRACE
  import "DPI-C" function void kz_stat(input int id, input int n);
`endif
  localparam int QW = $clog2(QD);

  logic [MID_W-1:0] q_id   [QD];
  logic [511:0]     q_data [QD];
  logic [63:0]      q_rdy  [QD];
  logic [QW-1:0]    q_head, q_tail;
  logic [QW:0]      q_cnt;
  logic [63:0]      now;
  logic [7:0]       ii_cnt;

  function automatic logic [31:0] xs32(input logic [31:0] x);
    x = x ^ (x << 13);
    x = x ^ (x >> 17);
    return x ^ (x << 5);
  endfunction
  logic [31:0]      rnd;              // xorshift32 state
  logic [63:0]      last_rdy;         // ready time of the youngest read
  logic [63:0]      rdy_n;
  logic             refuse;
  assign refuse = stall != 0 && rnd[6:0] < stall;
  always_comb begin
    logic [63:0] r;
    r = now + 64'((lat > 16'd1) ? lat : 16'd1);
    if (jitter != 0) r = r + 64'(rnd[15:8] % (9'(jitter) + 9'd1));
    rdy_n = (r > last_rdy) ? r : last_rdy;
  end

  logic gnt;
  assign gnt = req.valid && (ii_cnt == 0) && (req.we || q_cnt < QD) && !refuse;

  logic deq;
  assign deq = (q_cnt != 0) && (q_rdy[q_head] <= now);

  always_comb begin
    rsp        = '0;
    rsp.gnt    = gnt;
    rsp.rvalid = deq;
    rsp.rid    = q_id[q_head];
    rsp.rdata  = q_data[q_head];
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      q_head <= '0; q_tail <= '0; q_cnt <= '0; now <= '0; ii_cnt <= '0;
      rnd <= (seed == 0) ? 32'h2545F491 : seed; last_rdy <= '0;
    end else begin
      logic [QW:0] cnt;
      cnt = q_cnt;
      rnd <= xs32(rnd);
      now <= now + 1;
      if (ii_cnt != 0) ii_cnt <= ii_cnt - 1'b1;
      if (deq) begin q_head <= q_head + 1'b1; cnt = cnt - 1'b1; end
      if (gnt) begin
        ii_cnt <= (ii > 8'd1) ? ii - 8'd1 : 8'd0;
        if (req.we) begin
          for (int i = 0; i < 8; i++)
            kz_mem_write({8'd0, req.addr[55:6], 6'd0} + 64'(i * 8), req.wdata[i*64 +: 64], 8'hFF);
`ifdef KZ_TRACE
          kz_stat(ST_DRAM_WR, 1);
`endif
        end else begin
          for (int i = 0; i < 8; i++)
            q_data[q_tail][i*64 +: 64] <= kz_mem_read({8'd0, req.addr[55:6], 6'd0} + 64'(i * 8));
          q_id[q_tail]  <= req.id;
          q_rdy[q_tail] <= rdy_n;
          last_rdy      <= rdy_n;
          q_tail <= q_tail + 1'b1;
          cnt = cnt + 1'b1;
`ifdef KZ_TRACE
          kz_stat(ST_DRAM_RD, 1);
`endif
        end
      end
      q_cnt <= cnt;
    end
  end
endmodule
