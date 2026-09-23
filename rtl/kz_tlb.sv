// Fully-associative Sv39 TLB (4K / 2M / 1G pages). Combinational lookup,
// random replacement, global flush (sfence.vma flushes everything).
module kz_tlb
  import kz_pkg::*;
#(
  parameter int ENTRIES = 8
) (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        flush,
  // lookup
  input  logic [26:0] l_vpn,
  output logic        l_hit,
  output logic [43:0] l_ppn,      // already merged with vpn for superpages
  output logic [7:0]  l_perm,     // {D,A,G,U,X,W,R,V}
  // second lookup port (I-side run-ahead prefetcher; tie off when unused)
  input  logic [26:0] l2_vpn,
  output logic        l2_hit,
  output logic [43:0] l2_ppn,
  output logic [7:0]  l2_perm,
  // fill (from the page-table walker; caller qualifies f_valid)
  input  logic        f_valid,
  input  ptw_rsp_t    f
);
  logic              v     [ENTRIES];
  logic [26:0]       vpn   [ENTRIES];
  logic [43:0]       ppn   [ENTRIES];
  logic [1:0]        lvl   [ENTRIES];
  logic [7:0]        perm  [ENTRIES];
  logic [$clog2(ENTRIES)-1:0] repl;

  function automatic void lookup(input logic [26:0] q, output logic hit, output logic [43:0] pp,
                                 output logic [7:0] pm);
    hit = 1'b0; pp = '0; pm = '0;
    for (int i = 0; i < ENTRIES; i++) begin
      logic m;
      unique case (lvl[i])
        2'd2:    m = (vpn[i][26:18] == q[26:18]);
        2'd1:    m = (vpn[i][26:9]  == q[26:9]);
        default: m = (vpn[i]        == q);
      endcase
      if (v[i] && m) begin
        hit = 1'b1;
        pm  = perm[i];
        unique case (lvl[i])
          2'd2:    pp = {ppn[i][43:18], q[17:0]};
          2'd1:    pp = {ppn[i][43:9],  q[8:0]};
          default: pp = ppn[i];
        endcase
      end
    end
  endfunction

  always_comb begin
    lookup(l_vpn, l_hit, l_ppn, l_perm);
    lookup(l2_vpn, l2_hit, l2_ppn, l2_perm);
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < ENTRIES; i++) begin
        v[i] <= 1'b0; vpn[i] <= '0; ppn[i] <= '0; lvl[i] <= '0; perm[i] <= '0;
      end
      repl <= '0;
    end else begin
      if (flush) begin
        for (int i = 0; i < ENTRIES; i++) v[i] <= 1'b0;
      end else if (f_valid) begin
        logic done;
        done = 1'b0;
        for (int i = 0; i < ENTRIES; i++) begin
          if (!done && !v[i]) begin
            done = 1'b1;
            v[i] <= 1'b1; vpn[i] <= f.vpn; ppn[i] <= f.ppn; lvl[i] <= f.level; perm[i] <= f.perm;
          end
        end
        if (!done) begin
          v[repl] <= 1'b1; vpn[repl] <= f.vpn; ppn[repl] <= f.ppn; lvl[repl] <= f.level; perm[repl] <= f.perm;
          repl <= repl + 1'b1;
        end
      end
    end
  end
endmodule
