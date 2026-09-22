// L1 data cache: 16 KiB, 4-way, 64 B lines, write-back / write-allocate,
// blocking (one refill at a time).  Physically indexed & tagged (the LSU
// translates before accessing).
//
// Ports (all combinational lookups on flop arrays):
//   * ld  : load read; hit -> data this cycle; miss -> refill started
//   * ptw : 8-byte read for the page-table walker (req/gnt/rvalid)
//   * st  : byte-masked write (store drain / AMO); hit -> done this cycle
//   * flush (fence.i): write back all dirty lines
module kz_dcache
  import kz_pkg::*;
#(
  parameter int SETS = 64,
  parameter int WAYS = 4
) (
  input  logic         clk,
  input  logic         rst_n,
  // load port
  input  logic         ld_req,
  input  logic [55:0]  ld_addr,
  output logic         ld_hit,
  output logic [63:0]  ld_data,
  // ptw port
  input  logic         ptw_req,
  input  logic [55:0]  ptw_addr,
  output logic         ptw_gnt,
  output logic         ptw_rvalid,
  output logic [63:0]  ptw_rdata,
  // store port
  input  dc_st_req_t   st,
  output logic         st_done,
  // flush
  input  logic         flush_req,
  output logic         flush_done,
  // memory
  output line_req_t    mem_req,
  input  line_rsp_t    mem_rsp
);
  logic         st_req;
  logic [55:0]  st_addr;
  logic [63:0]  st_data;
  logic [7:0]   st_mask;
  assign st_req  = st.valid;
  assign st_addr = st.addr;
  assign st_data = st.data;
  assign st_mask = st.mask;
  logic         mem_gnt, mem_rvalid;
  logic [511:0] mem_rdata;
  assign mem_gnt    = mem_rsp.gnt;
  assign mem_rvalid = mem_rsp.rvalid;
  assign mem_rdata  = mem_rsp.rdata;
  localparam int IW = $clog2(SETS);
  localparam int WW = $clog2(WAYS);
  localparam int TAGW = 56 - 6 - IW;

  logic [TAGW-1:0] tag   [SETS][WAYS];
  logic            valid [SETS][WAYS];
  logic            dirty [SETS][WAYS];
  logic [63:0]     data  [SETS][WAYS][8];
  logic [WW-1:0]   rr    [SETS];

  function automatic logic [IW-1:0] set_of(input logic [55:0] a); return a[6 +: IW]; endfunction
  function automatic logic [TAGW-1:0] tag_of(input logic [55:0] a); return a[55 -: TAGW]; endfunction

  // ---------------- lookups ----------------
  logic ld_h, pt_h, st_h;
  logic [WW-1:0] ld_w, pt_w, st_w;
  always_comb begin
    ld_h = 0; pt_h = 0; st_h = 0; ld_w = '0; pt_w = '0; st_w = '0;
    for (int w = 0; w < WAYS; w++) begin
      if (valid[set_of(ld_addr)][w]  && tag[set_of(ld_addr)][w]  == tag_of(ld_addr))  begin ld_h = 1; ld_w = WW'(w); end
      if (valid[set_of(ptw_addr)][w] && tag[set_of(ptw_addr)][w] == tag_of(ptw_addr)) begin pt_h = 1; pt_w = WW'(w); end
      if (valid[set_of(st_addr)][w]  && tag[set_of(st_addr)][w]  == tag_of(st_addr))  begin st_h = 1; st_w = WW'(w); end
    end
  end

  typedef enum logic [2:0] { S_IDLE, S_WB, S_WB_WAIT, S_RD, S_RD_WAIT, S_FL_SCAN, S_FL_WB, S_FL_WAIT } st_e;
  st_e st_q;
  logic [55:0]   miss_addr;
  logic [WW-1:0] miss_way;
  logic [IW+WW:0] fl_idx;   // flush scan index (set*WAYS + way), one extra bit for end

  logic idle;
  assign idle = (st_q == S_IDLE);

  assign ld_hit  = ld_req && ld_h;
  assign ld_data = data[set_of(ld_addr)][ld_w][ld_addr[5:3]];

  assign st_done = st_req && st_h && idle && !flush_req;

  logic [63:0] st_merged;
  always_comb begin
    st_merged = data[set_of(st_addr)][st_w][st_addr[5:3]];
    for (int b = 0; b < 8; b++) if (st_mask[b]) st_merged[b*8 +: 8] = st_data[b*8 +: 8];
  end
  assign ptw_gnt = ptw_req && pt_h && idle && !ld_req;

  // refill trigger
  logic         start_miss;
  logic [55:0]  start_addr;
  always_comb begin
    start_miss = 1'b0;
    start_addr = '0;
    if (idle && !flush_req) begin
      if (ld_req && !ld_h)            begin start_miss = 1'b1; start_addr = ld_addr;  end
      else if (ptw_req && !pt_h && !ld_req) begin start_miss = 1'b1; start_addr = ptw_addr; end
      else if (st_req && !st_h && !ld_req && !ptw_req) begin start_miss = 1'b1; start_addr = st_addr; end
    end
  end

  // memory interface
  logic [IW-1:0] fl_set;
  logic [WW-1:0] fl_way;
  assign fl_set = fl_idx[WW +: IW];
  assign fl_way = fl_idx[WW-1:0];

  always_comb begin
    mem_req = '0;
    unique case (st_q)
      S_WB: begin
        mem_req.valid = 1'b1; mem_req.we = 1'b1;
        mem_req.addr  = {tag[set_of(miss_addr)][miss_way], set_of(miss_addr), 6'd0};
        for (int i = 0; i < 8; i++) mem_req.wdata[i*64 +: 64] = data[set_of(miss_addr)][miss_way][i];
      end
      S_RD: begin
        mem_req.valid = 1'b1; mem_req.we = 1'b0;
        mem_req.addr  = {miss_addr[55:6], 6'd0};
      end
      S_FL_WB: begin
        mem_req.valid = 1'b1; mem_req.we = 1'b1;
        mem_req.addr  = {tag[fl_set][fl_way], fl_set, 6'd0};
        for (int i = 0; i < 8; i++) mem_req.wdata[i*64 +: 64] = data[fl_set][fl_way][i];
      end
      default: ;
    endcase
  end

  assign flush_done = (st_q == S_FL_SCAN) && (fl_idx[IW+WW] == 1'b1);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st_q <= S_IDLE;
      for (int s = 0; s < SETS; s++) begin
        rr[s] <= '0;
        for (int w = 0; w < WAYS; w++) begin
          valid[s][w] <= 1'b0; dirty[s][w] <= 1'b0; tag[s][w] <= '0;
          for (int i = 0; i < 8; i++) data[s][w][i] <= '0;
        end
      end
      miss_addr <= '0; miss_way <= '0; fl_idx <= '0;
      ptw_rvalid <= 1'b0; ptw_rdata <= '0;
    end else begin
      ptw_rvalid <= ptw_gnt;
      ptw_rdata  <= data[set_of(ptw_addr)][pt_w][ptw_addr[5:3]];

      // store hit write
      if (st_done) begin
        data[set_of(st_addr)][st_w][st_addr[5:3]] <= st_merged;
        dirty[set_of(st_addr)][st_w] <= 1'b1;
      end

      unique case (st_q)
        S_IDLE: begin
          if (flush_req) begin
            fl_idx <= '0;
            st_q <= S_FL_SCAN;
          end else if (start_miss) begin
            logic [WW-1:0] vw;
            logic found;
            found = 1'b0;
            vw = rr[set_of(start_addr)];
            for (int w = 0; w < WAYS; w++)
              if (!found && !valid[set_of(start_addr)][w]) begin found = 1'b1; vw = WW'(w); end
            if (!found) rr[set_of(start_addr)] <= rr[set_of(start_addr)] + 1'b1;
            miss_addr <= start_addr;
            miss_way  <= vw;
            st_q <= (valid[set_of(start_addr)][vw] && dirty[set_of(start_addr)][vw]) ? S_WB : S_RD;
          end
        end
        S_WB:      if (mem_gnt) st_q <= S_WB_WAIT;
        S_WB_WAIT: if (mem_rvalid) begin
          dirty[set_of(miss_addr)][miss_way] <= 1'b0;
          valid[set_of(miss_addr)][miss_way] <= 1'b0;
          st_q <= S_RD;
        end
        S_RD:      if (mem_gnt) st_q <= S_RD_WAIT;
        S_RD_WAIT: if (mem_rvalid) begin
          for (int i = 0; i < 8; i++) data[set_of(miss_addr)][miss_way][i] <= mem_rdata[i*64 +: 64];
          tag  [set_of(miss_addr)][miss_way] <= tag_of(miss_addr);
          valid[set_of(miss_addr)][miss_way] <= 1'b1;
          dirty[set_of(miss_addr)][miss_way] <= 1'b0;
          st_q <= S_IDLE;
        end
        S_FL_SCAN: begin
          if (fl_idx[IW+WW]) begin
            st_q <= S_IDLE;
          end else if (valid[fl_set][fl_way] && dirty[fl_set][fl_way]) begin
            st_q <= S_FL_WB;
          end else begin
            fl_idx <= fl_idx + 1'b1;
          end
        end
        S_FL_WB:   if (mem_gnt) st_q <= S_FL_WAIT;
        S_FL_WAIT: if (mem_rvalid) begin
          dirty[fl_set][fl_way] <= 1'b0;
          fl_idx <= fl_idx + 1'b1;
          st_q <= S_FL_SCAN;
        end
        default: st_q <= S_IDLE;
      endcase
    end
  end
`ifdef KZ_DEBUG
  int dbg_cyc = 0;
  always_ff @(posedge clk) dbg_cyc <= dbg_cyc + 1;
  always_ff @(posedge clk) if (dbg_cyc > 15000 && dbg_cyc < 15005)
    $display("%0t DC st=%0d ld_req=%b ptw_req=%b st_req=%b st_h=%b flush_req=%b ptw_addr=%h st_addr=%h",
             $time, st_q, ld_req, ptw_req, st_req, st_h, flush_req, ptw_addr, st_addr);
`endif
endmodule
