// Integer execution units: ALU, BRU (combinational), pipelined multiplier
// (3 stages), iterative radix-2 divider.

// ---------------------------------------------------------------------------
module kz_alu
  import kz_pkg::*;
(
  input  logic [5:0]  op,
  input  logic        word,     // 32-bit operation, sign-extended result
  input  logic        zext_a,   // Zba .uw: zero-extend operand A from 32 bits
  input  logic [63:0] a_in,
  input  logic [63:0] b,
  output logic [63:0] y
);
  logic [63:0] a, r;
  logic [5:0]  sh;
  assign a  = zext_a ? {32'd0, a_in[31:0]} : a_in;
  assign sh = word ? {1'b0, b[4:0]} : b[5:0];

  function automatic logic [6:0] clz64(input logic [63:0] v);
    logic [6:0] n;
    n = 7'd64;
    for (int i = 0; i < 64; i++) if (v[i]) n = 7'(63 - i);
    return n;
  endfunction
  function automatic logic [6:0] ctz64(input logic [63:0] v);
    logic [6:0] n;
    n = 7'd64;
    for (int i = 63; i >= 0; i--) if (v[i]) n = 7'(i);
    return n;
  endfunction
  function automatic logic [6:0] cpop64(input logic [63:0] v);
    logic [6:0] n;
    n = '0;
    for (int i = 0; i < 64; i++) n += 7'(v[i]);
    return n;
  endfunction

  always_comb begin
    logic [31:0] aw;
    aw = a[31:0];
    unique case (op)
      ALU_ADD:    r = a + b;
      ALU_SUB:    r = a - b;
      ALU_SLL:    r = a << sh;
      ALU_SLT:    r = {63'd0, $signed(a) < $signed(b)};
      ALU_SLTU:   r = {63'd0, a < b};
      ALU_XOR:    r = a ^ b;
      ALU_SRL:    r = word ? {32'd0, aw >> sh} : a >> sh;
      ALU_SRA:    r = word ? {32'd0, 32'($signed(aw) >>> sh)} : 64'($signed(a) >>> sh);
      ALU_OR:     r = a | b;
      ALU_AND:    r = a & b;
      ALU_LUI:    r = b;
      // ---------------- Zba ----------------
      ALU_SH1ADD: r = (a << 1) + b;
      ALU_SH2ADD: r = (a << 2) + b;
      ALU_SH3ADD: r = (a << 3) + b;
      // ---------------- Zbb ----------------
      ALU_ANDN:   r = a & ~b;
      ALU_ORN:    r = a | ~b;
      ALU_XNOR:   r = ~(a ^ b);
      ALU_CLZ:    r = word ? 64'(clz64({aw, 32'hFFFF_FFFF})) : 64'(clz64(a));
      ALU_CTZ:    r = word ? 64'(ctz64({32'hFFFF_FFFF, aw})) : 64'(ctz64(a));
      ALU_CPOP:   r = word ? 64'(cpop64({32'd0, aw})) : 64'(cpop64(a));
      ALU_MAX:    r = ($signed(a) > $signed(b)) ? a : b;
      ALU_MAXU:   r = (a > b) ? a : b;
      ALU_MIN:    r = ($signed(a) < $signed(b)) ? a : b;
      ALU_MINU:   r = (a < b) ? a : b;
      ALU_SEXTB:  r = {{56{a[7]}}, a[7:0]};
      ALU_SEXTH:  r = {{48{a[15]}}, a[15:0]};
      ALU_ZEXTH:  r = {48'd0, a[15:0]};
      ALU_ROL:    r = word ? {32'd0, 32'((aw << sh[4:0]) | (aw >> (6'd32 - {1'b0, sh[4:0]})))}
                           : (a << sh) | (a >> (7'd64 - {1'b0, sh}));
      ALU_ROR:    r = word ? {32'd0, 32'((aw >> sh[4:0]) | (aw << (6'd32 - {1'b0, sh[4:0]})))}
                           : (a >> sh) | (a << (7'd64 - {1'b0, sh}));
      ALU_ORCB:   for (int i = 0; i < 8; i++) r[i*8 +: 8] = (a[i*8 +: 8] != 8'd0) ? 8'hFF : 8'h00;
      ALU_REV8:   for (int i = 0; i < 8; i++) r[i*8 +: 8] = a[(7-i)*8 +: 8];
      // ---------------- Zbs ----------------
      ALU_BCLR:   r = a & ~(64'd1 << b[5:0]);
      ALU_BEXT:   r = {63'd0, a[b[5:0]]};
      ALU_BINV:   r = a ^ (64'd1 << b[5:0]);
      ALU_BSET:   r = a | (64'd1 << b[5:0]);
      default:    r = '0;
    endcase
    y = word ? sext32(r[31:0]) : r;
  end
endmodule

// ---------------------------------------------------------------------------
module kz_bru
  import kz_pkg::*;
(
  input  logic [4:0]  op,
  input  logic [63:0] a,
  input  logic [63:0] b,
  input  logic [63:0] pc,
  input  logic [63:0] imm,
  input  logic        rvc,
  input  logic        pred_taken,
  input  logic [63:0] pred_target,
  output logic        taken,
  output logic [63:0] next_pc,
  output logic [63:0] link,
  output logic        mispredict
);
  logic [63:0] seq;
  assign seq  = pc + (rvc ? 64'd2 : 64'd4);
  assign link = seq;
  always_comb begin
    unique case (op)
      BR_EQ:   taken = (a == b);
      BR_NE:   taken = (a != b);
      BR_LT:   taken = ($signed(a) <  $signed(b));
      BR_GE:   taken = ($signed(a) >= $signed(b));
      BR_LTU:  taken = (a <  b);
      BR_GEU:  taken = (a >= b);
      BR_JAL:  taken = 1'b1;
      BR_JALR: taken = 1'b1;
      default: taken = 1'b0;
    endcase
    if (op == BR_JALR) next_pc = taken ? ((a + imm) & ~64'd1) : seq;
    else               next_pc = taken ? (pc + imm) : seq;
    mispredict = next_pc != (pred_taken ? pred_target : seq);
  end
endmodule

// ---------------------------------------------------------------------------
// 3-stage multiplier: X1 (operand capture), X2 (multiply), X3 (select).
module kz_mul
  import kz_pkg::*;
(
  input  logic              clk,
  input  logic              rst_n,
  input  logic              flush,
  input  logic              in_valid,
  input  logic [4:0]        in_op,
  input  logic              in_word,
  input  logic [63:0]       in_a,
  input  logic [63:0]       in_b,
  input  logic [PREG_W-1:0] in_pdst,
  input  logic              in_wen,
  input  logic [ROB_W-1:0]  in_rob,
  output wb_t               out,
  // early wakeup: op in X1 appears on the bus two cycles later
  output logic              early_valid,
  output logic [PREG_W-1:0] early_tag
);
  logic              v1, v2, v3;
  logic [4:0]        op1, op2, op3;
  logic              w1, w2, w3;
  logic [PREG_W-1:0] p1, p2, p3;
  logic              e1, e2, e3;
  logic [ROB_W-1:0]  r1, r2, r3;
  logic [64:0]       a1, b1;
  logic [129:0]      prod2;
  logic [63:0]       res3;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v1 <= 0; v2 <= 0; v3 <= 0;
      op1 <= '0; op2 <= '0; op3 <= '0; w1 <= 0; w2 <= 0; w3 <= 0;
      p1 <= '0; p2 <= '0; p3 <= '0; e1 <= 0; e2 <= 0; e3 <= 0; r1 <= '0; r2 <= '0; r3 <= '0;
      a1 <= '0; b1 <= '0; prod2 <= '0; res3 <= '0;
    end else begin
      v1 <= in_valid && !flush; op1 <= in_op; w1 <= in_word; p1 <= in_pdst; e1 <= in_wen; r1 <= in_rob;
      // sign-extend operands to 65 bits according to op
      a1 <= {(in_op == MUL_MULH || in_op == MUL_MULHSU) ? in_a[63] : 1'b0, in_a};
      b1 <= {(in_op == MUL_MULH) ? in_b[63] : 1'b0, in_b};

      v2 <= v1 && !flush; op2 <= op1; w2 <= w1; p2 <= p1; e2 <= e1; r2 <= r1;
      prod2 <= 130'($signed(a1) * $signed(b1));

      v3 <= v2 && !flush; op3 <= op2; w3 <= w2; p3 <= p2; e3 <= e2; r3 <= r2;
      if (w2)                  res3 <= sext32(prod2[31:0]);
      else if (op2 == MUL_MUL) res3 <= prod2[63:0];
      else                     res3 <= prod2[127:64];
    end
  end

  assign out.valid   = v3 && !flush;
  assign out.pdst    = p3;
  assign out.wen     = e3;
  assign out.data    = res3;
  assign out.rob_idx = r3;

  assign early_valid = v1 && e1 && !flush;
  assign early_tag   = p1;
endmodule

// ---------------------------------------------------------------------------
// Iterative radix-2 divider (64 + 2 cycles).
module kz_div
  import kz_pkg::*;
(
  input  logic              clk,
  input  logic              rst_n,
  input  logic              flush,
  input  logic              in_valid,
  input  logic [4:0]        in_op,
  input  logic              in_word,
  input  logic [63:0]       in_a,
  input  logic [63:0]       in_b,
  input  logic [PREG_W-1:0] in_pdst,
  input  logic              in_wen,
  input  logic [ROB_W-1:0]  in_rob,
  output logic              busy,
  output wb_t               out
);
  typedef enum logic [1:0] { D_IDLE, D_RUN, D_DONE } st_e;
  st_e st;
  logic [63:0] dvd, dvs, quo, rem;
  logic [6:0]  cnt;
  logic        neg_q, neg_r, is_rem, word, special;
  logic [63:0] special_val;
  logic [PREG_W-1:0] pdst;
  logic        wen;
  logic [ROB_W-1:0] rob;
  logic [63:0] result;

  assign busy = (st != D_IDLE);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st <= D_IDLE; dvd <= '0; dvs <= '0; quo <= '0; rem <= '0; cnt <= '0;
      neg_q <= 0; neg_r <= 0; is_rem <= 0; word <= 0; special <= 0; special_val <= '0;
      pdst <= '0; wen <= 0; rob <= '0; result <= '0;
    end else if (flush) begin
      st <= D_IDLE;
    end else begin
      unique case (st)
        D_IDLE: if (in_valid) begin
          logic sgn;
          logic [63:0] a, b;
          sgn = (in_op == DIV_DIV) || (in_op == DIV_REM);
          if (in_word) begin
            a = sgn ? sext32(in_a[31:0]) : {32'd0, in_a[31:0]};
            b = sgn ? sext32(in_b[31:0]) : {32'd0, in_b[31:0]};
          end else begin
            a = in_a; b = in_b;
          end
          is_rem <= (in_op == DIV_REM) || (in_op == DIV_REMU);
          word   <= in_word;
          pdst   <= in_pdst; wen <= in_wen; rob <= in_rob;
          neg_q  <= sgn && (a[63] ^ b[63]);
          neg_r  <= sgn && a[63];
          dvd    <= (sgn && a[63]) ? -a : a;
          dvs    <= (sgn && b[63]) ? -b : b;
          quo    <= '0; rem <= '0; cnt <= 7'd64;
          // special cases
          if (b == 64'd0) begin
            special <= 1'b1;
            special_val <= ((in_op == DIV_REM) || (in_op == DIV_REMU)) ? a : '1;
          end else if (sgn && b == '1 && ((in_word && a == 64'hFFFF_FFFF_8000_0000) ||
                                          (!in_word && a == 64'h8000_0000_0000_0000))) begin
            special <= 1'b1;
            special_val <= ((in_op == DIV_REM)) ? 64'd0 : a;
          end else begin
            special <= 1'b0;
          end
          st <= D_RUN;
        end
        D_RUN: begin
          if (special) begin
            result <= word ? sext32(special_val[31:0]) : special_val;
            st <= D_DONE;
          end else if (cnt == 0) begin
            logic [63:0] q, r, res;
            q = neg_q ? -quo : quo;
            r = neg_r ? -rem : rem;
            res = is_rem ? r : q;
            result <= word ? sext32(res[31:0]) : res;
            st <= D_DONE;
          end else begin
            logic [64:0] rr;
            rr = {rem, dvd[63]};
            dvd <= {dvd[62:0], 1'b0};
            if (rr >= {1'b0, dvs}) begin
              rem <= 64'(rr - {1'b0, dvs});
              quo <= {quo[62:0], 1'b1};
            end else begin
              rem <= rr[63:0];
              quo <= {quo[62:0], 1'b0};
            end
            cnt <= cnt - 1'b1;
          end
        end
        D_DONE: st <= D_IDLE;
        default: st <= D_IDLE;
      endcase
    end
  end

  assign out.valid   = (st == D_DONE) && !flush;
  assign out.pdst    = pdst;
  assign out.wen     = wen;
  assign out.data    = result;
  assign out.rob_idx = rob;
endmodule
