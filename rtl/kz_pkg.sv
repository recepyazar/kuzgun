// ============================================================================
// Kuzgun RV64GC out-of-order core — shared package
// ----------------------------------------------------------------------------
// Microarchitecture summary (see docs/ARCHITECTURE.md for details):
//   * N-wide decode / rename / dispatch / commit (see Configuration)
//   * Unified 64-bit physical register file shared by integer and FP
//     architectural registers (single tag space => single wakeup network)
//   * Recovery is performed at commit (retirement RAT + freelist rewind);
//     branch mispredicts redirect the frontend early (at execute)
//   * Branch prediction: fetch-stage BTB steers fetch, decode-stage
//     TAGE-SC-L (+RAS) is the authoritative direction predictor
// ============================================================================
package kz_pkg;

  // --------------------------------------------------------------------------
  // Configuration
  //   Select a preset with +define+KZ_CFG_1W / KZ_CFG_4W (default: 2-wide).
  //   FETCH_BYTES : aligned fetch block per cycle (8 or 16)
  //   DEC_W       : decode = rename = dispatch width
  //   COMMIT_W    : retire width
  //   INT_PORTS   : integer issue ports (port 0: ALU+BRU+MUL+DIV, others ALU)
  // --------------------------------------------------------------------------
  localparam int XLEN      = 64;
  localparam int VLEN      = 39;          // Sv39 virtual address bits
  localparam int PLEN      = 56;          // physical address bits

  // Small presets: the 1W widths plus knob defaults (each still overridable
  // with -DKZ_<KNOB>).
  //   MIN   smallest Linux-capable core: RV64IMAC, M/S/U + Sv39, bimodal
  //         predictor, 4 KiB I$ / D$, no L2, no prefetchers, no FPU
  //   TINY  RV64IMC, M mode only, static prediction, 2 KiB I$ / D$, small
  //         windows (bare-metal / RTOS)
`ifdef KZ_CFG_MIN
  `define KZ_CFG_1W
  `ifndef KZ_HAS_F
    `define KZ_HAS_F 0
  `endif
  `ifndef KZ_HAS_D
    `define KZ_HAS_D 0
  `endif
  `ifndef KZ_HAS_ZBA
    `define KZ_HAS_ZBA 0
  `endif
  `ifndef KZ_HAS_ZBB
    `define KZ_HAS_ZBB 0
  `endif
  `ifndef KZ_HAS_ZBS
    `define KZ_HAS_ZBS 0
  `endif
  `ifndef KZ_BP_DIR
    `define KZ_BP_DIR 1
  `endif
  `ifndef KZ_HAS_ITTAGE
    `define KZ_HAS_ITTAGE 0
  `endif
  `ifndef KZ_RAS_N
    `define KZ_RAS_N 8
  `endif
  `ifndef KZ_BTB_ENTRIES
    `define KZ_BTB_ENTRIES 64
  `endif
  `ifndef KZ_IC_SETS
    `define KZ_IC_SETS 32
  `endif
  `ifndef KZ_IC_WAYS
    `define KZ_IC_WAYS 2
  `endif
  `ifndef KZ_IC_MSHR
    `define KZ_IC_MSHR 2
  `endif
  `ifndef KZ_DC_SETS
    `define KZ_DC_SETS 32
  `endif
  `ifndef KZ_DC_WAYS
    `define KZ_DC_WAYS 2
  `endif
  `ifndef KZ_DC_MSHR
    `define KZ_DC_MSHR 4
  `endif
  `ifndef KZ_HAS_L2
    `define KZ_HAS_L2 0
  `endif
  `ifndef KZ_HAS_IPF
    `define KZ_HAS_IPF 0
  `endif
  `ifndef KZ_HAS_DPF
    `define KZ_HAS_DPF 0
  `endif
  `ifndef KZ_ITLB_N
    `define KZ_ITLB_N 4
  `endif
  `ifndef KZ_DTLB_N
    `define KZ_DTLB_N 8
  `endif
`endif
`ifdef KZ_CFG_TINY
  `define KZ_CFG_1W
  `ifndef KZ_HAS_A
    `define KZ_HAS_A 0
  `endif
  `ifndef KZ_HAS_F
    `define KZ_HAS_F 0
  `endif
  `ifndef KZ_HAS_D
    `define KZ_HAS_D 0
  `endif
  `ifndef KZ_HAS_ZBA
    `define KZ_HAS_ZBA 0
  `endif
  `ifndef KZ_HAS_ZBB
    `define KZ_HAS_ZBB 0
  `endif
  `ifndef KZ_HAS_ZBS
    `define KZ_HAS_ZBS 0
  `endif
  `ifndef KZ_HAS_S
    `define KZ_HAS_S 0
  `endif
  `ifndef KZ_HAS_U
    `define KZ_HAS_U 0
  `endif
  `ifndef KZ_BP_DIR
    `define KZ_BP_DIR 2
  `endif
  `ifndef KZ_HAS_ITTAGE
    `define KZ_HAS_ITTAGE 0
  `endif
  `ifndef KZ_RAS_N
    `define KZ_RAS_N 0
  `endif
  `ifndef KZ_BTB_ENTRIES
    `define KZ_BTB_ENTRIES 0
  `endif
  `ifndef KZ_ROB_SIZE
    `define KZ_ROB_SIZE 16
  `endif
  `ifndef KZ_NUM_PREG
    `define KZ_NUM_PREG 80
  `endif
  `ifndef KZ_IQ_INT
    `define KZ_IQ_INT 4
  `endif
  `ifndef KZ_IQ_FP
    `define KZ_IQ_FP 4
  `endif
  `ifndef KZ_MEMQ_SIZE
    `define KZ_MEMQ_SIZE 4
  `endif
  `ifndef KZ_STQ_SIZE
    `define KZ_STQ_SIZE 4
  `endif
  `ifndef KZ_FQ_SIZE
    `define KZ_FQ_SIZE 8
  `endif
  `ifndef KZ_IC_SETS
    `define KZ_IC_SETS 16
  `endif
  `ifndef KZ_IC_WAYS
    `define KZ_IC_WAYS 2
  `endif
  `ifndef KZ_IC_MSHR
    `define KZ_IC_MSHR 1
  `endif
  `ifndef KZ_DC_SETS
    `define KZ_DC_SETS 16
  `endif
  `ifndef KZ_DC_WAYS
    `define KZ_DC_WAYS 2
  `endif
  `ifndef KZ_DC_MSHR
    `define KZ_DC_MSHR 2
  `endif
  `ifndef KZ_HAS_L2
    `define KZ_HAS_L2 0
  `endif
  `ifndef KZ_HAS_IPF
    `define KZ_HAS_IPF 0
  `endif
  `ifndef KZ_HAS_DPF
    `define KZ_HAS_DPF 0
  `endif
  `ifndef KZ_ITLB_N
    `define KZ_ITLB_N 2
  `endif
  `ifndef KZ_DTLB_N
    `define KZ_DTLB_N 2
  `endif
`endif

  // preset values (P_*), see the knob list below
`ifdef KZ_CFG_1W
  localparam int P_FETCH_BYTES = 8;
  localparam int P_DEC_W       = 1;
  localparam int P_COMMIT_W    = 1;
  localparam int P_INT_PORTS   = 1;
  localparam int P_NUM_PREG    = 96;
  localparam int P_ROB_SIZE    = 32;
  localparam int P_IQ_INT      = 8;
  localparam int P_IQ_FP       = 8;
  localparam int P_MEMQ_SIZE   = 8;
  localparam int P_STQ_SIZE    = 8;
  localparam int P_FQ_SIZE     = 8;
`elsif KZ_CFG_4W
  localparam int P_FETCH_BYTES = 16;
  localparam int P_DEC_W       = 4;
  localparam int P_COMMIT_W    = 4;
  localparam int P_INT_PORTS   = 3;
  localparam int P_NUM_PREG    = 192;
  localparam int P_ROB_SIZE    = 128;
  localparam int P_IQ_INT      = 32;
  localparam int P_IQ_FP       = 16;
  localparam int P_MEMQ_SIZE   = 32;
  localparam int P_STQ_SIZE    = 32;
  localparam int P_FQ_SIZE     = 32;
`else
  localparam int P_FETCH_BYTES = 8;
  localparam int P_DEC_W       = 2;
  localparam int P_COMMIT_W    = 2;
  localparam int P_INT_PORTS   = 2;
  localparam int P_NUM_PREG    = 128;
  localparam int P_ROB_SIZE    = 64;
  localparam int P_IQ_INT      = 16;
  localparam int P_IQ_FP       = 12;
  localparam int P_MEMQ_SIZE   = 16;
  localparam int P_STQ_SIZE    = 16;
  localparam int P_FQ_SIZE     = 16;
`endif
  localparam int P_BP_DIR      = 0;
  localparam int P_HAS_ITTAGE  = 1;
  localparam int P_RAS_N       = 16;
  localparam int P_BTB_ENTRIES = 512;
  localparam int P_TAGE_NT     = 12;
  localparam int P_TAGE_LOGT   = 11;
  localparam int P_TAGE_LOGB   = 13;

  // --------------------------------------------------------------------------
  // Knobs: each preset value can be overridden with +define+KZ_<NAME>=<value>
  // (Makefile: make sim DEFS="-DKZ_ROB_SIZE=16 -DKZ_BP_DIR=2").
  //   BP_DIR       direction predictor: 0 TAGE-SC-L, 1 bimodal, 2 static
  //                (backward taken, forward not taken)
  //   HAS_ITTAGE   indirect target predictor (0: BTB target / fall-through)
  //   RAS_N        return address stack entries (0: none)
  //   BTB_ENTRIES  fetch BTB entries (0: none, fetch is sequential and
  //                decode / execute redirect)
  //   TAGE_NT / TAGE_LOGT / TAGE_LOGB  tagged tables, log2 entries per
  //                tagged table, log2 bimodal entries (BP_DIR 0; LOGB also
  //                sizes the bimodal predictor of BP_DIR 1)
  // --------------------------------------------------------------------------
`ifdef KZ_FETCH_BYTES
  localparam int FETCH_BYTES = `KZ_FETCH_BYTES;
`else
  localparam int FETCH_BYTES = P_FETCH_BYTES;
`endif
`ifdef KZ_DEC_W
  localparam int DEC_W = `KZ_DEC_W;
`else
  localparam int DEC_W = P_DEC_W;
`endif
`ifdef KZ_COMMIT_W
  localparam int COMMIT_W = `KZ_COMMIT_W;
`else
  localparam int COMMIT_W = P_COMMIT_W;
`endif
`ifdef KZ_INT_PORTS
  localparam int INT_PORTS = `KZ_INT_PORTS;
`else
  localparam int INT_PORTS = P_INT_PORTS;
`endif
`ifdef KZ_NUM_PREG
  localparam int NUM_PREG = `KZ_NUM_PREG;
`else
  localparam int NUM_PREG = P_NUM_PREG;
`endif
`ifdef KZ_ROB_SIZE
  localparam int ROB_SIZE = `KZ_ROB_SIZE;
`else
  localparam int ROB_SIZE = P_ROB_SIZE;
`endif
`ifdef KZ_IQ_INT
  localparam int IQ_INT = `KZ_IQ_INT;
`else
  localparam int IQ_INT = P_IQ_INT;
`endif
`ifdef KZ_IQ_FP
  localparam int IQ_FP = `KZ_IQ_FP;
`else
  localparam int IQ_FP = P_IQ_FP;
`endif
`ifdef KZ_MEMQ_SIZE
  localparam int MEMQ_SIZE = `KZ_MEMQ_SIZE;
`else
  localparam int MEMQ_SIZE = P_MEMQ_SIZE;
`endif
`ifdef KZ_STQ_SIZE
  localparam int STQ_SIZE = `KZ_STQ_SIZE;
`else
  localparam int STQ_SIZE = P_STQ_SIZE;
`endif
`ifdef KZ_FQ_SIZE
  localparam int FQ_SIZE = `KZ_FQ_SIZE;
`else
  localparam int FQ_SIZE = P_FQ_SIZE;
`endif
`ifdef KZ_BP_DIR
  localparam int BP_DIR = `KZ_BP_DIR;
`else
  localparam int BP_DIR = P_BP_DIR;
`endif
`ifdef KZ_HAS_ITTAGE
  localparam int HAS_ITTAGE = `KZ_HAS_ITTAGE;
`else
  localparam int HAS_ITTAGE = P_HAS_ITTAGE;
`endif
`ifdef KZ_RAS_N
  localparam int RAS_N = `KZ_RAS_N;
`else
  localparam int RAS_N = P_RAS_N;
`endif
`ifdef KZ_BTB_ENTRIES
  localparam int BTB_ENTRIES = `KZ_BTB_ENTRIES;
`else
  localparam int BTB_ENTRIES = P_BTB_ENTRIES;
`endif
`ifdef KZ_TAGE_NT
  localparam int TAGE_NT = `KZ_TAGE_NT;
`else
  localparam int TAGE_NT = P_TAGE_NT;
`endif
`ifdef KZ_TAGE_LOGT
  localparam int TAGE_LOGT = `KZ_TAGE_LOGT;
`else
  localparam int TAGE_LOGT = P_TAGE_LOGT;
`endif
`ifdef KZ_TAGE_LOGB
  localparam int TAGE_LOGB = `KZ_TAGE_LOGB;
`else
  localparam int TAGE_LOGB = P_TAGE_LOGB;
`endif

  // knob ranges
  localparam int BIM_LOGB = 10;      // bimodal predictor (BP_DIR 1): 1024 counters
  // synthesis/simulation fail at elaboration if a knob is out of range
  typedef logic [(BP_DIR >= 0 && BP_DIR <= 2) ? 0 : -1 : 0] chk_bp_dir_t;
  typedef logic [(RAS_N == 0 || (RAS_N >= 2 && (RAS_N & (RAS_N - 1)) == 0)) ? 0 : -1 : 0] chk_ras_n_t;
  typedef logic [(BTB_ENTRIES == 0 || (BTB_ENTRIES >= 4 && (BTB_ENTRIES & (BTB_ENTRIES - 1)) == 0)) ? 0 : -1 : 0] chk_btb_t;
  typedef logic [(TAGE_NT >= 1 && TAGE_NT <= 12) ? 0 : -1 : 0] chk_tage_nt_t;

  localparam int FETCH_SLOTS = FETCH_BYTES / 2;   // halfword slots per fetch block
  localparam int FSLOT_W     = $clog2(FETCH_SLOTS);
  localparam int FOFF_W      = $clog2(FETCH_BYTES);
  localparam int BTB_WAYS    = 2;                 // fetch BTB associativity
  localparam int BTB_WAY_W   = $clog2(BTB_WAYS);
  localparam int PREG_W      = $clog2(NUM_PREG);
  localparam int ROB_W       = $clog2(ROB_SIZE);
  localparam int MEMQ_W      = $clog2(MEMQ_SIZE);
  localparam int STQ_W       = $clog2(STQ_SIZE);
  localparam int DEC_CW      = $clog2(DEC_W + 1);     // width of a 0..DEC_W count
  localparam int FQ_WIN      = 2 * DEC_W;             // fetch-queue entries visible to decode
  localparam int COMMIT_CW   = $clog2(COMMIT_W + 1);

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
  localparam logic [63:0] TEST_BASE  = 64'h0000_0000_0010_0000;   // sifive,test0 finisher
  localparam logic [63:0] TEST_SIZE  = 64'h0000_0000_0000_1000;
  localparam logic [63:0] BROM_BASE  = 64'h0000_0000_0000_1000;
  localparam logic [63:0] BROM_SIZE  = 64'h0000_0000_0000_F000;

  function automatic logic is_dram(input logic [63:0] pa);
    return (pa >= DRAM_BASE) && (pa < DRAM_BASE + DRAM_SIZE);
  endfunction
  function automatic logic is_io(input logic [63:0] pa);
    return ((pa >= CLINT_BASE) && (pa < CLINT_BASE + CLINT_SIZE)) ||
           ((pa >= PLIC_BASE)  && (pa < PLIC_BASE  + PLIC_SIZE))  ||
           ((pa >= UART_BASE)  && (pa < UART_BASE  + UART_SIZE))  ||
           ((pa >= TEST_BASE)  && (pa < TEST_BASE  + TEST_SIZE));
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

  // ALU ops (RV64I + B = Zba/Zbb/Zbs)
  localparam logic [5:0] ALU_ADD    = 6'd0;
  localparam logic [5:0] ALU_SUB    = 6'd1;
  localparam logic [5:0] ALU_SLL    = 6'd2;
  localparam logic [5:0] ALU_SLT    = 6'd3;
  localparam logic [5:0] ALU_SLTU   = 6'd4;
  localparam logic [5:0] ALU_XOR    = 6'd5;
  localparam logic [5:0] ALU_SRL    = 6'd6;
  localparam logic [5:0] ALU_SRA    = 6'd7;
  localparam logic [5:0] ALU_OR     = 6'd8;
  localparam logic [5:0] ALU_AND    = 6'd9;
  localparam logic [5:0] ALU_LUI    = 6'd10;   // result = imm
  // Zba
  localparam logic [5:0] ALU_SH1ADD = 6'd11;   // (a << 1) + b   (.uw: a zero-extended)
  localparam logic [5:0] ALU_SH2ADD = 6'd12;
  localparam logic [5:0] ALU_SH3ADD = 6'd13;
  // Zbb
  localparam logic [5:0] ALU_ANDN   = 6'd14;
  localparam logic [5:0] ALU_ORN    = 6'd15;
  localparam logic [5:0] ALU_XNOR   = 6'd16;
  localparam logic [5:0] ALU_CLZ    = 6'd17;
  localparam logic [5:0] ALU_CTZ    = 6'd18;
  localparam logic [5:0] ALU_CPOP   = 6'd19;
  localparam logic [5:0] ALU_MAX    = 6'd20;
  localparam logic [5:0] ALU_MAXU   = 6'd21;
  localparam logic [5:0] ALU_MIN    = 6'd22;
  localparam logic [5:0] ALU_MINU   = 6'd23;
  localparam logic [5:0] ALU_SEXTB  = 6'd24;
  localparam logic [5:0] ALU_SEXTH  = 6'd25;
  localparam logic [5:0] ALU_ZEXTH  = 6'd26;
  localparam logic [5:0] ALU_ROL    = 6'd27;
  localparam logic [5:0] ALU_ROR    = 6'd28;
  localparam logic [5:0] ALU_ORCB   = 6'd29;
  localparam logic [5:0] ALU_REV8   = 6'd30;
  // Zbs
  localparam logic [5:0] ALU_BCLR   = 6'd31;
  localparam logic [5:0] ALU_BEXT   = 6'd32;
  localparam logic [5:0] ALU_BINV   = 6'd33;
  localparam logic [5:0] ALU_BSET   = 6'd34;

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
    logic [5:0]   op;
    logic         word;        // *W instructions (32-bit result, sign-extended)
    logic         zext_a;      // Zba *.uw: operand A zero-extended from 32 bits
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
    logic         btb_hit;     // fetch-time BTB hit / way (for BTB training without a read)
    logic [BTB_WAY_W-1:0] btb_way;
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

  // --------------------------------------------------------------------------
  // Writeback / wakeup / completion port map
  //   [0 .. INT_PORTS-1] : integer ALU ports (port 0 also BRU)
  //   WB_MUL, WB_DIV, WB_MEM, WB_FPU, WB_SYS
  // Early wakeups (fixed latency) are broadcast two cycles before the value
  // appears on the bus; late wakeups in the cycle the PRF is written.
  // --------------------------------------------------------------------------
  localparam int WB_MUL   = INT_PORTS;
  localparam int WB_DIV   = INT_PORTS + 1;
  localparam int WB_MEM   = INT_PORTS + 2;
  localparam int WB_FPU   = INT_PORTS + 3;
  localparam int WB_SYS   = INT_PORTS + 4;
  localparam int NUM_WB   = INT_PORTS + 5;
  localparam int WK_LDE   = NUM_WB;          // early (A-stage) wakeup of a load that has its data
  localparam int NUM_WAKE = NUM_WB + 1;
  // completion ports: int ports, MUL, DIV, LSU(A), LSU(M), FPU
  localparam int NCMPL    = INT_PORTS + 5;

  // --------------------------------------------------------------------------
  // Interface structs
  // --------------------------------------------------------------------------
  // Fetch queue entry (frontend -> decode)
  typedef struct packed {
    logic [63:0] pc;
    logic [31:0] raw;          // 16-bit (zero-extended) or 32-bit instruction
    logic        btb_taken;
    logic [63:0] btb_target;   // predicted target (taken) or the stored target of the hit entry
    logic        btb_hit;      // the BTB holds an entry for this pc (so training needs no BTB read)
    logic [BTB_WAY_W-1:0] btb_way;
    logic        exc;
    logic [5:0]  cause;
    logic [63:0] tval;
  } fetch_entry_t;

  // Frontend redirect
  typedef struct packed {
    logic        valid;
    logic [63:0] pc;
  } redirect_t;

  // BTB training
  typedef struct packed {
    logic        valid;
    logic [63:0] pc;
    logic [63:0] target;
    logic        cond;
    logic        taken;
    logic        hit;          // fetch found an entry for pc in way `way`
    logic [BTB_WAY_W-1:0] way;
    logic        same_tgt;     // hit and the stored target equals `target` (no array write)
  } btb_upd_t;

  // Predictor / RAS commit-time training
  typedef struct packed {
    logic        valid;
    logic [63:0] pc;
    cf_e         cf;
    logic [1:0]  btype;        // predictor branch type: 0 direct, 1 cond, 2 indirect
    logic        taken;
    logic [63:0] target;       // actual next pc
    logic        rvc;
  } bp_commit_t;

  // predictor branch type of a uop
  function automatic logic [1:0] bp_type(input cf_e cf, input logic [4:0] op);
    if (cf == CF_BR) return 2'd1;
    if (cf == CF_JALR || cf == CF_RET || (cf == CF_CALL && op == BR_JALR)) return 2'd2;
    return 2'd0;
  endfunction

  // Page-table walker
  typedef struct packed {
    logic        valid;
    logic [26:0] vpn;
  } ptw_req_t;

  typedef struct packed {
    logic        valid;
    logic        is_d;         // response belongs to the DTLB
    logic        pf;           // page fault
    logic        af;           // access fault
    logic [26:0] vpn;
    logic [43:0] ppn;
    logic [1:0]  level;        // 0: 4K 1: 2M 2: 1G
    logic [7:0]  perm;         // {D,A,G,U,X,W,R,V}
  } ptw_rsp_t;

  // PMP (physical memory protection): PMP_N entries (presets: 16, MIN 8,
  // TINY 0; 0 = none, accesses never checked, pmp CSRs read as 0).  Granularity 4 bytes; OFF / TOR /
  // NA4 / NAPOT; L locks an entry and applies it to M mode.  As Spike:
  // lowest-numbered match decides, a partial match fails, no match fails
  // for S / U and passes for M.
`ifdef KZ_PMP_N
  localparam int PMP_N = `KZ_PMP_N;
`elsif KZ_CFG_TINY
  localparam int PMP_N = 0;          // M mode only
`elsif KZ_CFG_MIN
  localparam int PMP_N = 8;
`else
  localparam int PMP_N = 16;         // 1W / 2W / 4W
`endif
  localparam int PMP_NE = (PMP_N > 0) ? PMP_N : 1;

  // Architectural state broadcast from the CSR file
  typedef struct packed {
    logic [1:0]  priv;
    logic        sv39;
    logic [43:0] satp_ppn;
    logic        mprv;
    logic [1:0]  mpp;
    logic        sum;
    logic        mxr;
    logic        fs_off;
    logic [2:0]  frm;
    logic        tvm;
    logic        tw;
    logic        tsr;
    logic [PMP_NE-1:0][7:0]  pmp_cfg;    // {L, 0, 0, A[1:0], X, W, R}
    logic [PMP_NE-1:0][53:0] pmp_addr;   // pmpaddr (physical address >> 2)
  } csr_state_t;

  // may <len> bytes at physical address pa be accessed (acc: {X, W, R})
  // with privilege priv?
  function automatic logic pmp_ok(input csr_state_t c, input logic [55:0] pa, input int len,
                                  input logic [1:0] priv, input logic [2:0] acc);
    logic [53:0] w0, w1;              // word addresses of the first and last byte
    if (PMP_N == 0) return 1'b1;
    w0 = pa[55:2];
    w1 = 54'((pa + 56'(len - 1)) >> 2);
    for (int i = 0; i < PMP_N; i++) begin
      logic m0, m1;
      logic [53:0] lo, mask;
      m0 = 1'b0; m1 = 1'b0;
      unique case (c.pmp_cfg[i][4:3])
        2'd1: begin                   // TOR
                lo = (i == 0) ? '0 : c.pmp_addr[i - 1];
                m0 = w0 >= lo && w0 < c.pmp_addr[i];
                m1 = w1 >= lo && w1 < c.pmp_addr[i];
              end
        2'd2: begin m0 = w0 == c.pmp_addr[i]; m1 = w1 == c.pmp_addr[i]; end    // NA4
        2'd3: begin                   // NAPOT: trailing ones of pmpaddr give the size
                mask = c.pmp_addr[i] ^ (c.pmp_addr[i] + 54'd1);              // ones up to the first zero
                m0 = (w0 & ~mask) == (c.pmp_addr[i] & ~mask);
                m1 = (w1 & ~mask) == (c.pmp_addr[i] & ~mask);
              end
        default: ;
      endcase
      if (m0 || m1) begin
        if (!(m0 && m1)) return 1'b0;                      // partial match
        if (priv == PRIV_M && !c.pmp_cfg[i][7]) return 1'b1;
        return (acc & ~c.pmp_cfg[i][2:0]) == 3'b000;
      end
    end
    return priv == PRIV_M;
  endfunction

  // Cache-line memory port (I$ refill, D$ refill/writeback, L2 <-> DRAM).
  // A request is accepted in the cycle gnt is high.  Reads return exactly
  // one response carrying the request id; writes are posted (no response).
  // The accepting level applies requests in acceptance order, so a write
  // followed by a read of the same line always returns the written data.
  // Harts: NUM_HARTS cores, each with its own L1s, sharing the memory system
  // and the IO devices (no coherence yet: software keeps data private).
`ifdef KZ_NUM_HARTS
  localparam int NUM_HARTS = `KZ_NUM_HARTS;
`else
  localparam int NUM_HARTS = 1;
`endif
  localparam int HART_W = (NUM_HARTS > 1) ? $clog2(NUM_HARTS) : 0;
  localparam int HID_W  = (HART_W > 0) ? HART_W : 1;   // for hart-number signals
  // Request id: {hart, source, index}. A core produces the low 6 bits (its
  // hart bits are 0); kz_memsys inserts the hart number on the way down and
  // clears it again in the response to the core.
  localparam int MID_W = 6 + HART_W;           // request id width
  localparam logic [MID_W-1:0] MID_IC = MID_W'(6'h00); // I$ ids: 0x00..0x0F
  localparam logic [MID_W-1:0] MID_DC = MID_W'(6'h10); // D$ ids: 0x10..0x1F (MSHR index)
  typedef struct packed {
    logic             valid;
    logic             we;
    logic [MID_W-1:0] id;
    logic [55:0]      addr;
    logic [511:0]     wdata;
  } line_req_t;

  typedef struct packed {
    logic             gnt;
    logic             rvalid;      // read data valid
    logic [MID_W-1:0] rid;
    logic [511:0]     rdata;
  } line_rsp_t;

  // ------------------------------------------------------------------------
  // Coherence channels between the L1s and the L2 (multicore, M3; used only
  // when COH = NUM_HARTS > 1).  TileLink-C style: every channel is a
  // valid / ready pair; a message moves in a cycle with both high.
  // Permissions: N (none = I), B (branch = S), T (trunk = E or M).
  // Priority (deadlock freedom): E > D > C > B > A — a channel may wait only
  // on higher-priority channels.  One active transaction per line at the L2;
  // the L2 closes it when the GrantAck (E) arrives.
  // Protocol: plans/tr/coherence_spec.md, model: formal/coherence.
  // ------------------------------------------------------------------------
  localparam int COH = (NUM_HARTS > 1) ? 1 : 0;
  localparam int SRC_W  = MID_W;               // requester: {hart, MID_IC / MID_DC | MSHR}
  localparam int SINK_W = 4;                   // L2 transaction (MSHR) number
  typedef enum logic [1:0] { A_NTOB, A_NTOT, A_BTOT, A_GET } a_op_e;
  typedef enum logic [1:0] { C_PACK, C_PACKD, C_REL, C_RELD } c_op_e;   // ProbeAck(Data), Release(Data)
  typedef enum logic [1:0] { D_GRANT, D_GRANTD, D_ACCD, D_RELACK } d_op_e;
  // shrink parameter of ProbeAck / Release: what the L1 had -> what it keeps
  typedef enum logic [2:0] { SH_TTOB, SH_TTON, SH_BTON, SH_TTOT, SH_BTOB, SH_NTON } shrink_e;

  typedef struct packed {
    logic              valid;
    a_op_e             op;
    logic [55:6]       line;
    logic [SRC_W-1:0]  source;
  } coh_a_t;
  typedef struct packed {                     // L2 -> one L1
    logic              valid;
    logic              to_n;                  // Probe(toN), else Probe(toB)
    logic [55:6]       line;
  } coh_b_t;
  typedef struct packed {
    logic              valid;
    c_op_e             op;
    shrink_e           param;
    logic [55:6]       line;
    logic [SRC_W-1:0]  source;
    logic [511:0]      data;                  // C_PACKD / C_RELD
  } coh_c_t;
  typedef struct packed {                     // L2 -> one L1
    logic              valid;
    d_op_e             op;
    logic              to_t;                  // Grant(Data): T, else B
    logic [SRC_W-1:0]  source;                // the requester's id (routes the message)
    logic [SINK_W-1:0] sink;                  // L2 transaction, echoed in the GrantAck
    logic [511:0]      data;                  // D_GRANTD / D_ACCD
  } coh_d_t;
  typedef struct packed {
    logic              valid;
    logic [SINK_W-1:0] sink;
  } coh_e_t;

  // Memory hierarchy sizes (see rtl/kz_memsys.sv, rtl/kz_l2.sv, rtl/kz_dcache.sv)
  // ISA knobs (override with -DKZ_<NAME>=0): an extension that is off is not
  // built (its instructions are illegal).  D needs F; S needs U.
`ifdef KZ_HAS_M
  localparam bit HAS_M = `KZ_HAS_M;
`else
  localparam bit HAS_M = 1;
`endif
`ifdef KZ_HAS_A
  localparam bit HAS_A = `KZ_HAS_A;
`else
  localparam bit HAS_A = 1;
`endif
`ifdef KZ_HAS_F
  localparam bit HAS_F = `KZ_HAS_F;
`else
  localparam bit HAS_F = 1;
`endif
`ifdef KZ_HAS_D
  localparam bit HAS_D = `KZ_HAS_D;
`else
  localparam bit HAS_D = 1;
`endif
`ifdef KZ_HAS_C
  localparam bit HAS_C = `KZ_HAS_C;
`else
  localparam bit HAS_C = 1;
`endif
`ifdef KZ_HAS_ZBA
  localparam bit HAS_ZBA = `KZ_HAS_ZBA;
`else
  localparam bit HAS_ZBA = 1;
`endif
`ifdef KZ_HAS_ZBB
  localparam bit HAS_ZBB = `KZ_HAS_ZBB;
`else
  localparam bit HAS_ZBB = 1;
`endif
`ifdef KZ_HAS_ZBS
  localparam bit HAS_ZBS = `KZ_HAS_ZBS;
`else
  localparam bit HAS_ZBS = 1;
`endif
`ifdef KZ_HAS_S
  localparam bit HAS_S = `KZ_HAS_S;
`else
  localparam bit HAS_S = 1;
`endif
`ifdef KZ_HAS_U
  localparam bit HAS_U = `KZ_HAS_U;
`else
  localparam bit HAS_U = 1;
`endif
  typedef logic [((!HAS_D || HAS_F) && (!HAS_S || HAS_U)) ? 0 : -1 : 0] chk_isa_t;
  localparam bit HAS_B = HAS_ZBA && HAS_ZBB && HAS_ZBS;   // misa.B: all three
  // misa of this build (MXL = 2); the default build gives 8000_0000_0014_112F
  function automatic logic [63:0] misa_impl();
    logic [63:0] m;
    m = 64'h8000_0000_0000_0000;
    m[0] = HAS_A; m[1] = HAS_B; m[2] = HAS_C; m[3] = HAS_D; m[5] = HAS_F;
    m[8] = 1'b1;  m[12] = HAS_M; m[18] = HAS_S; m[20] = HAS_U;
    return m;
  endfunction
  localparam logic [63:0] MISA_IMPL = misa_impl();
  // extension enables seen by the decoder (compile time; misa may clear more)
  typedef struct packed {
    logic m, a, f, d, c, zba, zbb, zbs;
  } ext_en_t;
  localparam ext_en_t EXT_IMPL = '{m: HAS_M, a: HAS_A, f: HAS_F, d: HAS_D, c: HAS_C,
                                   zba: HAS_ZBA, zbb: HAS_ZBB, zbs: HAS_ZBS};

  // memory-hierarchy knobs (override with -DKZ_<NAME>)
  //   HAS_L2     L2 present (0: the L1s talk to DRAM directly; no L2 logic)
  //   L2_SETS    L2 sets (512 x 8 ways x 64 B = 256 KiB)
  //   L2_WAYS    L2 ways
  //   L2_MSHR    L2 outstanding misses (<= 16)
  //   IC_SETS    I$ sets (2..64, power of two: VIPT index inside the page)
  //   IC_WAYS    I$ ways (power of two)
  //   IC_MSHR    I$ outstanding line fills (<= 16)
  //   HAS_IPF    I$ next-line / fetch-directed prefetcher present
  //   DC_SETS    D$ sets (2..64, power of two)
  //   DC_WAYS    D$ ways (power of two, >= 2)
  //   DC_MSHR    D$ outstanding line misses (<= 16)
  //   HAS_DPF    D$ stride prefetcher present
  //   DC_PF_ENT  stride prefetcher table entries
  //   ITLB_N     ITLB entries
  //   DTLB_N     DTLB entries
`ifdef KZ_HAS_L2
  localparam int HAS_L2 = `KZ_HAS_L2;
`else
  localparam int HAS_L2 = 1;
`endif
`ifdef KZ_L2_SETS
  localparam int L2_SETS = `KZ_L2_SETS;
`else
  localparam int L2_SETS = 512;
`endif
`ifdef KZ_L2_WAYS
  localparam int L2_WAYS = `KZ_L2_WAYS;
`else
  localparam int L2_WAYS = 8;
`endif
`ifdef KZ_L2_MSHR
  localparam int L2_MSHR = `KZ_L2_MSHR;
`else
  localparam int L2_MSHR = 16;
`endif
`ifdef KZ_IC_SETS
  localparam int IC_SETS = `KZ_IC_SETS;
`else
  localparam int IC_SETS = 64;
`endif
`ifdef KZ_IC_WAYS
  localparam int IC_WAYS = `KZ_IC_WAYS;
`else
  localparam int IC_WAYS = 4;
`endif
`ifdef KZ_IC_MSHR
  localparam int IC_MSHR = `KZ_IC_MSHR;
`else
  localparam int IC_MSHR = 8;
`endif
`ifdef KZ_HAS_IPF
  localparam int HAS_IPF = `KZ_HAS_IPF;
`else
  localparam int HAS_IPF = 1;
`endif
`ifdef KZ_DC_SETS
  localparam int DC_SETS = `KZ_DC_SETS;
`else
  localparam int DC_SETS = 64;
`endif
`ifdef KZ_DC_WAYS
  localparam int DC_WAYS = `KZ_DC_WAYS;
`else
  localparam int DC_WAYS = 4;
`endif
`ifdef KZ_DC_MSHR
  localparam int DC_MSHR = `KZ_DC_MSHR;
`else
  localparam int DC_MSHR = 16;
`endif
`ifdef KZ_HAS_DPF
  localparam int HAS_DPF = `KZ_HAS_DPF;
`else
  localparam int HAS_DPF = 1;
`endif
`ifdef KZ_DC_PF_ENT
  localparam int DC_PF_ENT = `KZ_DC_PF_ENT;
`else
  localparam int DC_PF_ENT = 16;
`endif
`ifdef KZ_ITLB_N
  localparam int ITLB_N = `KZ_ITLB_N;
`else
  localparam int ITLB_N = 8;
`endif
`ifdef KZ_DTLB_N
  localparam int DTLB_N = `KZ_DTLB_N;
`else
  localparam int DTLB_N = 16;
`endif
  localparam int L2_LAT     = 10;              // L2 hit: request accept -> response (cycles)
  localparam int DC_LMQ     = MEMQ_SIZE / 2;   // parked load misses (non-blocking loads)
  localparam int IC_PF_DEG  = 2;               // I$ next-line prefetch degree
  function automatic bit pow2(input int n); return n > 0 && (n & (n - 1)) == 0; endfunction
  typedef logic [(pow2(IC_SETS) && IC_SETS >= 2 && IC_SETS <= 64 && pow2(IC_WAYS)) ? 0 : -1 : 0] chk_ic_t;
  typedef logic [(pow2(DC_SETS) && DC_SETS >= 2 && DC_SETS <= 64 && pow2(DC_WAYS) && DC_WAYS >= 2) ? 0 : -1 : 0] chk_dc_t;
  typedef logic [(IC_MSHR >= 1 && IC_MSHR <= 16 && DC_MSHR >= 2 && DC_MSHR <= 16 && L2_MSHR >= 2 && L2_MSHR <= 16) ? 0 : -1 : 0] chk_mshr_t;
  typedef logic [(pow2(L2_SETS) && pow2(L2_WAYS) && L2_WAYS >= 2) ? 0 : -1 : 0] chk_l2_t;

  // Simulation statistics (DPI kz_stat, names in tb/tb_main.cpp)
  localparam int ST_IC_ACC      = 0;   // I$ fetch-block lookups that delivered
  localparam int ST_IC_MISS     = 1;   // I$ demand misses (new fills)
  localparam int ST_IC_STALL    = 2;   // cycles fetch waited for a missing I$ line
  localparam int ST_DC_LD       = 3;   // loads looked up in the D$ (first M cycle)
  localparam int ST_DC_LD_MISS  = 4;   // load primary misses (MSHR allocated)
  localparam int ST_DC_LD_MERGE = 5;   // load secondary misses (merged into an MSHR)
  localparam int ST_DC_ST_MISS  = 6;   // store / AMO misses
  localparam int ST_DC_PTW_MISS = 7;   // page-table-walker misses
  localparam int ST_DC_WB       = 8;   // dirty line writebacks
  localparam int ST_LSU_MSTALL  = 9;   // cycles the LSU M stage stalled on a D$ miss
  localparam int ST_LMQ_FULL    = 10;  // cycles a load miss could not park
  localparam int ST_ROB_MEM     = 11;  // no-commit cycles with an unfinished load/store at ROB head
  localparam int ST_ROB_STALL   = 12;  // no-commit cycles
  localparam int ST_L2_RD       = 13;
  localparam int ST_L2_RD_MISS  = 14;
  localparam int ST_L2_WR       = 15;
  localparam int ST_L2_WR_MISS  = 16;
  localparam int ST_DRAM_RD     = 17;
  localparam int ST_DRAM_WR     = 18;
  localparam int ST_PF_ISSUE    = 19;  // prefetches sent to the next level
  localparam int ST_PF_USEFUL   = 20;  // first demand hit on a prefetched line
  localparam int ST_PF_LATE     = 21;  // demand miss merged into an in-flight prefetch
  localparam int ST_DC_MSHR_FULL= 22;  // cycles a miss waited for a free MSHR
  localparam int ST_L2_RD_MERGE = 23;  // L2 read merged into a pending L2 miss
  localparam int ST_IPF_ISSUE   = 24;  // I$ prefetches sent
  localparam int ST_IPF_USEFUL  = 25;  // first fetch hit on a prefetched I$ line
  localparam int ST_IPF_LATE    = 26;  // fetch miss merged into an in-flight I$ prefetch
  localparam int ST_IC_RDLOST   = 27;  // fetch cycles lost because an I$ fill write took the array port
  // Top-down commit-slot accounting: every cycle COMMIT_W slots are either
  // retired or charged to the reason the first non-retiring slot is stuck.
  localparam int TD_RETIRE      = 28;  // slot retired an instruction
  localparam int TD_BS_MISP     = 29;  // bad speculation: refill after a mispredict flush
  localparam int TD_BS_FLUSH    = 30;  // bad speculation: refill after another flush (trap, CSR, fence.i, xRET)
  localparam int TD_FE_ICACHE   = 31;  // frontend: fetch waits for an I$ line
  localparam int TD_FE_ITLB     = 32;  // frontend: ITLB miss (page walk)
  localparam int TD_FE_OTHER    = 33;  // frontend: fetch/decode bubbles (redirects, queue empty)
  localparam int TD_MEM_MISS    = 34;  // backend: load waits for a D$ miss
  localparam int TD_MEM_TLB     = 35;  // backend: memory op waits for a DTLB walk
  localparam int TD_MEM_OTHER   = 36;  // backend: memory op in the LSU pipeline (load-to-use latency, STQ full)
  localparam int TD_DIV         = 37;  // backend: integer divide
  localparam int TD_FPU         = 38;  // backend: floating point
  localparam int TD_MUL         = 39;  // backend: integer multiply
  localparam int TD_CORE        = 40;  // backend: ALU/branch op at the head not done yet (issue -> writeback latency)
  localparam int TD_SERIAL      = 41;  // serialising op at the head (CSR, fence, fence.i, sfence)
  localparam int TD_TRAP        = 42;  // exception / interrupt being taken
  localparam int TD_CFLIMIT     = 43;  // commit rule: one control-flow instruction per cycle
  localparam int TD_DISPATCH    = 44;  // uops dispatched (vs retired: wrong-path work)
  localparam int TD_MEM_OPND    = 45;  // backend: memory op in memQ waiting for its operands
  localparam int TD_MEM_QUEUE   = 46;  // backend: memory op ready but behind older ones in the in-order memQ
  localparam int TD_IDLE        = 47;  // WFI waiting for an interrupt (not part of the slot total)
  localparam int ST_LD_EARLY    = 48;  // loads whose consumers were woken early (from the A stage)
  localparam int ST_BP_WAIT     = 49;  // decode cycles waiting for predictor array words
  localparam int ST_BP_UQFULL   = 50;  // commit cycles a control-flow instruction waited for the predictor update queue
  localparam int ST_RET         = 51;  // committed returns (predicted by the RAS)
  localparam int ST_RET_MISP    = 52;  // ... of which mispredicted

  // Run-time "chicken bits" for the memory hierarchy (simulator plusargs
  // +no-l2 +no-nb +no-pf +pf-dist=N +no-inb +no-ipf), so one build covers every
  // ablation point.
  typedef struct packed {
    logic l2_off;      // bypass the L2 (L1s talk to DRAM directly)
    logic nb_off;      // blocking loads: a D$ load miss stalls the LSU
    logic pf_off;      // D$ prefetcher disabled
    logic [3:0] pf_dist; // prefetch distance in lines (+pf-dist=, default 8)
    logic inb_off;     // blocking I$: one refill at a time, no I-prefetch
    logic ipf_off;     // all I$ prefetching disabled
    logic csr_flush_all; // flush the pipeline on every CSR write (+csr-flush-all)
    logic ldwake_off;    // wake load consumers at write-back only (+no-ldwake)
    logic bp_1rd;        // predictor arrays: one read port shared by prediction and update (+bp-1rd)
    logic bp_static;     // static prediction: branches backward taken / forward not taken,
                         // no indirect predictor (+bp-static)
  } mem_cfg_t;

  // Uncached IO port (dword-aligned address, byte lanes)
  typedef struct packed {
    logic        valid;
    logic        we;
    logic [55:0] addr;
    logic [63:0] wdata;
    logic [7:0]  mask;
  } io_req_t;

  typedef struct packed {
    logic        gnt;
    logic        rvalid;
    logic [63:0] rdata;
  } io_rsp_t;

  // D-cache store port
  typedef struct packed {
    logic        valid;
    logic [55:0] addr;
    logic [63:0] data;
    logic [7:0]  mask;
    logic        m_op;     // the M-stage SC / AMO write (not a store-queue drain)
    logic        lock;     // COH: ownership request (mask 0) that locks the line (AMO / SC)
  } dc_st_req_t;

  // What commit needs of a uop (the ROB keeps only this, not the whole uop_t):
  // CSR instructions take their address / zimm / rs1-is-x0 from raw (they are
  // never compressed, so raw is the 32-bit instruction).
  typedef struct packed {
    logic [63:0]       pc;
    logic [31:0]       raw;
    logic              rvc;
    fu_e               fu;
    logic [5:0]        op;
    cf_e               cf;
    logic [4:0]        rd;
    logic              rd_en;
    logic              rd_fp;
    logic              exc;
    logic              rs1_en;
    logic [PREG_W-1:0] prs1;
    logic [PREG_W-1:0] pdst;
    logic [PREG_W-1:0] old_pdst;
  } rob_uop_t;

  function automatic rob_uop_t to_rob_uop(input uop_t u);
    return '{pc: u.pc, raw: u.raw, rvc: u.rvc, fu: u.fu, op: u.op, cf: u.cf, rd: u.rd, rd_en: u.rd_en,
             rd_fp: u.rd_fp, exc: u.exc, rs1_en: u.rs1_en, prs1: u.prs1, pdst: u.pdst, old_pdst: u.old_pdst};
  endfunction

  // ROB entry (head view)
  typedef struct packed {
    rob_uop_t    uop;
    logic        done;
    logic        exc;
    logic [5:0]  cause;
    logic [63:0] tval;
    logic        mispred;
    logic        taken;
    logic [63:0] target;
    logic [4:0]  fflags;
  } rob_entry_t;

  // Retirement info to rename
  typedef struct packed {
    logic              valid;
    logic              rd_en;
    logic              rd_fp;
    logic [4:0]        rd;
    logic [PREG_W-1:0] pdst;
    logic [PREG_W-1:0] old_pdst;
  } commit_t;

  // Performance counters
  typedef struct packed {
    logic [63:0] cycles;
    logic [63:0] instret;
    logic [63:0] cond_br;
    logic [63:0] cond_misp;
    logic [63:0] jalr;
    logic [63:0] jalr_misp;
    logic [63:0] dec_redirect;
  } perf_t;

  function automatic logic [63:0] sext32(input logic [31:0] v);
    return {{32{v[31]}}, v};
  endfunction

endpackage
