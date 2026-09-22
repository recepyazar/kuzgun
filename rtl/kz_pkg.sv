// ============================================================================
// Kuzgun RV64GC out-of-order core — shared package
// ----------------------------------------------------------------------------
// Microarchitecture summary (see docs/ARCHITECTURE.md for details):
//   * 2-wide decode / rename / dispatch / commit
//   * Unified 64-bit physical register file shared by integer and FP
//     architectural registers (single tag space => single wakeup network)
//   * Recovery is performed at commit (retirement RAT + freelist rewind);
//     branch mispredicts redirect the frontend early (at execute)
//   * Branch prediction: fetch-stage BTB steers fetch, decode-stage
//     TAGE-SC-L (+RAS) is the authoritative direction predictor
// ============================================================================
package kz_pkg;

  // --------------------------------------------------------------------------
  // Global parameters
  // --------------------------------------------------------------------------
  localparam int XLEN      = 64;
  localparam int VLEN      = 39;          // Sv39 virtual address bits
  localparam int PLEN      = 56;          // physical address bits

  localparam int NUM_PREG  = 128;
  localparam int PREG_W    = $clog2(NUM_PREG);
  localparam int ROB_SIZE  = 64;
  localparam int ROB_W     = $clog2(ROB_SIZE);
  localparam int IQ_INT    = 16;
  localparam int IQ_FP     = 12;
  localparam int MEMQ_SIZE = 16;
  localparam int MEMQ_W    = $clog2(MEMQ_SIZE);
  localparam int STQ_SIZE  = 16;
  localparam int STQ_W     = $clog2(STQ_SIZE);
  localparam int FQ_SIZE   = 16;          // fetch queue (instructions)

  localparam logic [63:0] RESET_PC = 64'h0000_0000_0000_1000;   // boot ROM (Spike-compatible reset vector)

  // Physical memory map (PMA)
  localparam logic [63:0] DRAM_BASE  = 64'h0000_0000_8000_0000;
  localparam logic [63:0] DRAM_SIZE  = 64'h0000_0000_8000_0000;  // 2 GiB window
  localparam logic [63:0] CLINT_BASE = 64'h0000_0000_0200_0000;
  localparam logic [63:0] CLINT_SIZE = 64'h0000_0000_000C_0000;
  localparam logic [63:0] PLIC_BASE  = 64'h0000_0000_0C00_0000;
  localparam logic [63:0] PLIC_SIZE  = 64'h0000_0000_0400_0000;
  localparam logic [63:0] UART_BASE  = 64'h0000_0000_1000_0000;
  localparam logic [63:0] UART_SIZE  = 64'h0000_0000_0000_1000;
  localparam logic [63:0] BROM_BASE  = 64'h0000_0000_0000_1000;
  localparam logic [63:0] BROM_SIZE  = 64'h0000_0000_0000_F000;

  function automatic logic is_dram(input logic [63:0] pa);
    return (pa >= DRAM_BASE) && (pa < DRAM_BASE + DRAM_SIZE);
  endfunction
  function automatic logic is_io(input logic [63:0] pa);
    return ((pa >= CLINT_BASE) && (pa < CLINT_BASE + CLINT_SIZE)) ||
           ((pa >= PLIC_BASE)  && (pa < PLIC_BASE  + PLIC_SIZE))  ||
           ((pa >= UART_BASE)  && (pa < UART_BASE  + UART_SIZE));
  endfunction
  function automatic logic is_brom(input logic [63:0] pa);
    return (pa >= BROM_BASE) && (pa < BROM_BASE + BROM_SIZE);
  endfunction

  // --------------------------------------------------------------------------
  // Privilege / exceptions
  // --------------------------------------------------------------------------
  typedef enum logic [1:0] { PRIV_U = 2'd0, PRIV_S = 2'd1, PRIV_M = 2'd3 } priv_e;

  localparam logic [5:0] EXC_IADDR_MISALIGN = 6'd0;
  localparam logic [5:0] EXC_IACCESS        = 6'd1;
  localparam logic [5:0] EXC_ILLEGAL        = 6'd2;
  localparam logic [5:0] EXC_BREAKPOINT     = 6'd3;
  localparam logic [5:0] EXC_LADDR_MISALIGN = 6'd4;
  localparam logic [5:0] EXC_LACCESS        = 6'd5;
  localparam logic [5:0] EXC_SADDR_MISALIGN = 6'd6;
  localparam logic [5:0] EXC_SACCESS        = 6'd7;
  localparam logic [5:0] EXC_ECALL_U        = 6'd8;
  localparam logic [5:0] EXC_ECALL_S        = 6'd9;
  localparam logic [5:0] EXC_ECALL_M        = 6'd11;
  localparam logic [5:0] EXC_IPAGE          = 6'd12;
  localparam logic [5:0] EXC_LPAGE          = 6'd13;
  localparam logic [5:0] EXC_SPAGE          = 6'd15;

  // --------------------------------------------------------------------------
  // Functional units / micro-op encoding
  // --------------------------------------------------------------------------
  typedef enum logic [2:0] {
    FU_ALU = 3'd0,   // integer ALU (both int ports)
    FU_BRU = 3'd1,   // branches & jumps (port 0 only)
    FU_MUL = 3'd2,   // pipelined multiplier (port 0 only)
    FU_DIV = 3'd3,   // iterative divider (port 0 only)
    FU_MEM = 3'd4,   // load/store/AMO (in-order memory queue)
    FU_FPU = 3'd5,   // floating point (FP issue queue)
    FU_SYS = 3'd6,   // executed at commit (CSR, fences, xRET, ecall, ...)
    FU_NOP = 3'd7    // completes at dispatch (nop-like, or decode exception)
  } fu_e;

  // ALU ops
  localparam logic [4:0] ALU_ADD  = 5'd0;
  localparam logic [4:0] ALU_SUB  = 5'd1;
  localparam logic [4:0] ALU_SLL  = 5'd2;
  localparam logic [4:0] ALU_SLT  = 5'd3;
  localparam logic [4:0] ALU_SLTU = 5'd4;
  localparam logic [4:0] ALU_XOR  = 5'd5;
  localparam logic [4:0] ALU_SRL  = 5'd6;
  localparam logic [4:0] ALU_SRA  = 5'd7;
  localparam logic [4:0] ALU_OR   = 5'd8;
  localparam logic [4:0] ALU_AND  = 5'd9;
  localparam logic [4:0] ALU_LUI  = 5'd10;   // result = imm

  // BRU ops
  localparam logic [4:0] BR_EQ   = 5'd0;
  localparam logic [4:0] BR_NE   = 5'd1;
  localparam logic [4:0] BR_LT   = 5'd4;
  localparam logic [4:0] BR_GE   = 5'd5;
  localparam logic [4:0] BR_LTU  = 5'd6;
  localparam logic [4:0] BR_GEU  = 5'd7;
  localparam logic [4:0] BR_JAL  = 5'd8;
  localparam logic [4:0] BR_JALR = 5'd9;

  // MUL / DIV ops
  localparam logic [4:0] MUL_MUL    = 5'd0;
  localparam logic [4:0] MUL_MULH   = 5'd1;
  localparam logic [4:0] MUL_MULHSU = 5'd2;
  localparam logic [4:0] MUL_MULHU  = 5'd3;
  localparam logic [4:0] DIV_DIV    = 5'd4;
  localparam logic [4:0] DIV_DIVU   = 5'd5;
  localparam logic [4:0] DIV_REM    = 5'd6;
  localparam logic [4:0] DIV_REMU   = 5'd7;

  // MEM ops
  localparam logic [4:0] MEM_LOAD  = 5'd0;
  localparam logic [4:0] MEM_STORE = 5'd1;
  localparam logic [4:0] MEM_LR    = 5'd2;
  localparam logic [4:0] MEM_SC    = 5'd3;
  localparam logic [4:0] MEM_AMO   = 5'd4;

  // AMO funct5 (carried verbatim in uop.amo_op)
  localparam logic [4:0] AMO_ADD  = 5'b00000;
  localparam logic [4:0] AMO_SWAP = 5'b00001;
  localparam logic [4:0] AMO_XOR  = 5'b00100;
  localparam logic [4:0] AMO_OR   = 5'b01000;
  localparam logic [4:0] AMO_AND  = 5'b01100;
  localparam logic [4:0] AMO_MIN  = 5'b10000;
  localparam logic [4:0] AMO_MAX  = 5'b10100;
  localparam logic [4:0] AMO_MINU = 5'b11000;
  localparam logic [4:0] AMO_MAXU = 5'b11100;

  // SYS ops (executed at commit)
  localparam logic [4:0] SYS_CSRRW  = 5'd1;
  localparam logic [4:0] SYS_CSRRS  = 5'd2;
  localparam logic [4:0] SYS_CSRRC  = 5'd3;
  localparam logic [4:0] SYS_ECALL  = 5'd8;
  localparam logic [4:0] SYS_EBREAK = 5'd9;
  localparam logic [4:0] SYS_MRET   = 5'd10;
  localparam logic [4:0] SYS_SRET   = 5'd11;
  localparam logic [4:0] SYS_WFI    = 5'd12;
  localparam logic [4:0] SYS_FENCE  = 5'd13;
  localparam logic [4:0] SYS_FENCEI = 5'd14;
  localparam logic [4:0] SYS_SFENCE = 5'd15;

  // FPU "own" ops that bypass fpnew
  localparam logic [4:0] FPX_FPNEW  = 5'd0;   // handled by fpnew
  localparam logic [4:0] FPX_MV_X_W = 5'd1;   // fmv.x.w  (fp -> int, sign extend)
  localparam logic [4:0] FPX_MV_X_D = 5'd2;   // fmv.x.d
  localparam logic [4:0] FPX_MV_W_X = 5'd3;   // fmv.w.x  (int -> fp, NaN box)
  localparam logic [4:0] FPX_MV_D_X = 5'd4;   // fmv.d.x

  // Control-flow class
  typedef enum logic [2:0] {
    CF_NONE = 3'd0,
    CF_BR   = 3'd1,   // conditional branch
    CF_JAL  = 3'd2,   // direct jump (non-call)
    CF_JALR = 3'd3,   // indirect jump (non-call, non-return)
    CF_CALL = 3'd4,   // jal/jalr with rd = x1/x5
    CF_RET  = 3'd5    // jalr x0, 0(x1/x5)
  } cf_e;

  // --------------------------------------------------------------------------
  // Micro-op
  // --------------------------------------------------------------------------
  typedef struct packed {
    logic [63:0]  pc;
    logic [31:0]  instr;       // expanded 32-bit instruction
    logic [31:0]  raw;         // raw bits (16 or 32) for tval
    logic         rvc;
    fu_e          fu;
    logic [4:0]   op;
    logic         word;        // *W instructions (32-bit result, sign-extended)
    // architectural operands
    logic [4:0]   rs1, rs2, rs3, rd;
    logic         rs1_en, rs2_en, rs3_en, rd_en;
    logic         rs1_fp, rs2_fp, rs3_fp, rd_fp;
    logic [63:0]  imm;
    logic         src1_pc;     // operand A = pc (auipc)
    logic         src2_imm;    // operand B = imm
    // memory
    logic [1:0]   msize;       // 0:B 1:H 2:W 3:D
    logic         munsigned;
    logic [4:0]   amo_op;      // funct5 of AMO
    // floating point
    logic [3:0]   fp_op;       // fpnew_pkg::operation_e
    logic         fp_mod;
    logic [2:0]   fp_rm;       // static rm (7 = dynamic)
    logic [2:0]   fp_srcfmt;   // fpnew_pkg::fp_format_e
    logic [2:0]   fp_dstfmt;
    logic [1:0]   fp_intfmt;   // fpnew_pkg::int_format_e
    // control flow
    cf_e          cf;
    logic         pred_taken;
    logic [63:0]  pred_target;
    // decode-time exception
    logic         exc;
    logic [5:0]   exc_cause;
    logic [63:0]  exc_tval;
    // rename results
    logic [PREG_W-1:0] prs1, prs2, prs3, pdst, old_pdst;
    logic [ROB_W-1:0]  rob_idx;
    logic [STQ_W-1:0]  stq_idx;
  } uop_t;

  // Result/writeback bus
  typedef struct packed {
    logic              valid;
    logic [PREG_W-1:0] pdst;
    logic              wen;          // write register file
    logic [63:0]       data;
    logic [ROB_W-1:0]  rob_idx;
  } wb_t;

  // Completion report to ROB
  typedef struct packed {
    logic              valid;
    logic [ROB_W-1:0]  rob_idx;
    logic              exc;
    logic [5:0]        cause;
    logic [63:0]       tval;
    // branch resolution
    logic              mispredict;
    logic              taken;
    logic [63:0]       target;       // actual next pc
    logic [4:0]        fflags;
  } cmpl_t;

  // Write-back / completion port count
  //   0: ALU0/BRU  1: ALU1  2: MUL  3: DIV  4: MEM  5: FPU  6: SYS(commit)
  localparam int NUM_WB = 7;

  // Wakeup: an early wakeup (for fixed latency units) is a tag broadcast two
  // cycles before the value appears on its writeback bus.  Late wakeups are
  // broadcast in the same cycle the value is written to the PRF.
  localparam int NUM_WAKE = 7;

  function automatic logic [63:0] sext32(input logic [31:0] v);
    return {{32{v[31]}}, v};
  endfunction

endpackage
