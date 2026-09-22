// Fully-associative Sv39 TLB (4K / 2M / 1G pages). Combinational lookup,
// random replacement, global flush (sfence.vma flushes everything).
module kz_tlb #(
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
  // fill
  input  logic        f_valid,
  input  logic [26:0] f_vpn,
  input  logic [43:0] f_ppn,
  input  logic [1:0]  f_level,    // 0: 4K, 1: 2M, 2: 1G
  input  logic [7:0]  f_perm
);
  logic              v     [ENTRIES];
  logic [26:0]       vpn   [ENTRIES];
  logic [43:0]       ppn   [ENTRIES];
  logic [1:0]        lvl   [ENTRIES];
  logic [7:0]        perm  [ENTRIES];
  logic [$clog2(ENTRIES)-1:0] repl;

  always_comb begin
    l_hit  = 1'b0;
    l_ppn  = '0;
    l_perm = '0;
    for (int i = 0; i < ENTRIES; i++) begin
      logic m;
      unique case (lvl[i])
        2'd2:    m = (vpn[i][26:18] == l_vpn[26:18]);
        2'd1:    m = (vpn[i][26:9]  == l_vpn[26:9]);
        default: m = (vpn[i]        == l_vpn);
      endcase
      if (v[i] && m) begin
        l_hit  = 1'b1;
        l_perm = perm[i];
        unique case (lvl[i])
          2'd2:    l_ppn = {ppn[i][43:18], l_vpn[17:0]};
          2'd1:    l_ppn = {ppn[i][43:9],  l_vpn[8:0]};
          default: l_ppn = ppn[i];
        endcase
      end
    end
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
            v[i] <= 1'b1; vpn[i] <= f_vpn; ppn[i] <= f_ppn; lvl[i] <= f_level; perm[i] <= f_perm;
          end
        end
        if (!done) begin
          v[repl] <= 1'b1; vpn[repl] <= f_vpn; ppn[repl] <= f_ppn; lvl[repl] <= f_level; perm[repl] <= f_perm;
          repl <= repl + 1'b1;
        end
      end
    end
  end
endmodule
