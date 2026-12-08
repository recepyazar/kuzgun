// ============================================================================
// CSR file, privilege state, trap / xRET logic, interrupt arbitration.
// All accesses happen at commit (non-speculatively).
// ============================================================================
module kz_csr
  import kz_pkg::*;
(
  input  logic         clk,
  input  logic         rst_n,
  // CSR instruction
  input  logic         c_valid,
  input  logic [1:0]   c_op,       // 1 RW, 2 RS, 3 RC
  input  logic [11:0]  c_addr,
  input  logic [63:0]  c_src,      // rs1 value or uimm
  input  logic         c_we,       // instruction writes (RW, or RS/RC with nonzero src field)
  output logic [63:0]  c_rdata,
  output logic         c_illegal,
  // trap entry
  input  logic         t_valid,
  input  logic         t_irq,
  input  logic [5:0]   t_code,
  input  logic [63:0]  t_epc,
  input  logic [63:0]  t_tval,
  output logic [63:0]  t_pc,
  // xRET
  input  logic         mret,
  input  logic         sret,
  output logic [63:0]  x_pc,
  // retirement
  input  logic [COMMIT_CW-1:0] n_retire,
  input  logic [4:0]   fflags_acc,
  input  logic         fs_dirty,
  // interrupts
  input  logic         mtip,
  input  logic         msip,
  input  logic         meip,
  input  logic         seip,
  input  logic [63:0]  mtime,
  input  logic [HID_W-1:0] hartid,
  output logic         irq_take,
  output logic [5:0]   irq_code,
  output logic         irq_pend_local,  // some interrupt pending & enabled in mie (WFI wake-up)
  // state to pipeline
  output csr_state_t   state
);
  // ---------------------------------------------------------------- state
  logic [1:0]  prv;
  // mstatus fields
  logic sie, mie, spie, mpie, spp, s_mprv, s_sum, s_mxr, s_tvm, s_tw, s_tsr;
  logic [1:0] s_mpp, s_fs;
  logic [63:0] medeleg, mideleg, mie_r, mip_r;   // mip_r holds SSIP/STIP/SEIP software bits
  logic [63:0] mtvec, stvec, mscratch, sscratch, mepc, sepc, mcause, scause, mtval, stval;
  logic [63:0] satp;
  logic [31:0] mcounteren, scounteren, mcountinhibit;
  logic [63:0] menvcfg, senvcfg;
  logic [63:0] mcycle, minstret;
  logic [4:0]  fflags;
  logic [2:0]  frm_r;

  localparam logic [63:0] MEDELEG_MASK = 64'h0000_0000_0000_B3FF;
  localparam logic [63:0] MIDELEG_MASK = 64'h0000_0000_0000_0222;
  localparam logic [63:0] MIE_MASK     = 64'h0000_0000_0000_0AAA;
  localparam logic [63:0] SIE_MASK     = 64'h0000_0000_0000_0222;

  assign state.priv     = prv;
  assign state.sv39     = (satp[63:60] == 4'd8);
  assign state.satp_ppn = satp[43:0];
  assign state.mprv     = s_mprv;
  assign state.mpp      = s_mpp;
  assign state.sum      = s_sum;
  assign state.mxr      = s_mxr;
  assign state.fs_off   = (s_fs == 2'b00);
  assign state.frm      = frm_r;
  assign state.tvm      = s_tvm;
  assign state.tw       = s_tw;
  assign state.tsr      = s_tsr;

  // ---------------------------------------------------------------- PMP
  // (Spike's WARL rules: a cfg write keeps L, A, X, W, R and drops W
  // without R; locked entries ignore writes; an address under a locked TOR
  // entry above it is locked too; next state on local copies, registered as
  // whole arrays)
  logic [7:0]  pmp_cfg_r  [PMP_NE];
  logic [53:0] pmp_addr_r [PMP_NE];
  for (genvar i = 0; i < PMP_NE; i++) begin : g_pmp_st
    assign state.pmp_cfg[i]  = (i < PMP_N) ? pmp_cfg_r[i]  : 8'd0;
    assign state.pmp_addr[i] = (i < PMP_N) ? pmp_addr_r[i] : 54'd0;
  end
  if (PMP_N > 0) begin : g_pmp
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        // reset as Spike (the platform may define it): entry 0 grants every
        // access (NAPOT over everything, R W X), so software unaware of PMP
        // runs; firmware reprograms the entries
        for (int i = 0; i < PMP_NE; i++) begin pmp_cfg_r[i] <= '0; pmp_addr_r[i] <= '0; end
        pmp_cfg_r[0]  <= 8'h1F;
        pmp_addr_r[0] <= '1;
      end else if (c_valid && c_we && !c_illegal && !t_valid) begin
        logic [7:0]  cn [PMP_NE];
        logic [53:0] an [PMP_NE];
        cn = pmp_cfg_r; an = pmp_addr_r;
        for (int i = 0; i < PMP_N; i++) begin
          logic [7:0] b;
          b = 8'h00;
          if ((c_addr == 12'h3A0 && i < 8) || (c_addr == 12'h3A2 && i >= 8)) begin
            b = wval[8*(i % 8) +: 8] & 8'h9F;
            if (!b[0]) b[1] = 1'b0;                       // W without R is reserved
            if (!pmp_cfg_r[i][7]) cn[i] = b;
          end
          if (c_addr == (12'h3B0 + 12'(i)) && !pmp_cfg_r[i][7] &&
              !(i + 1 < PMP_N && pmp_cfg_r[(i + 1) % PMP_NE][7] && pmp_cfg_r[(i + 1) % PMP_NE][4:3] == 2'd1))
            an[i] = wval[53:0];
        end
        pmp_cfg_r <= cn; pmp_addr_r <= an;
      end
    end
  end else begin : g_no_pmp
    always_comb for (int i = 0; i < PMP_NE; i++) begin pmp_cfg_r[i] = '0; pmp_addr_r[i] = '0; end
  end

  logic [63:0] mstatus_v, sstatus_v, mip_v;
  always_comb begin
    mstatus_v = '0;
    mstatus_v[1]  = sie;
    mstatus_v[3]  = mie;
    mstatus_v[5]  = spie;
    mstatus_v[7]  = mpie;
    mstatus_v[8]  = spp;
    mstatus_v[12:11] = s_mpp;
    mstatus_v[14:13] = s_fs;
    mstatus_v[17] = s_mprv;
    mstatus_v[18] = s_sum;
    mstatus_v[19] = s_mxr;
    mstatus_v[20] = s_tvm;
    mstatus_v[21] = s_tw;
    mstatus_v[22] = s_tsr;
    mstatus_v[33:32] = HAS_U ? 2'd2 : 2'd0;     // UXL / SXL: 0 when the mode does not exist
    mstatus_v[35:34] = HAS_S ? 2'd2 : 2'd0;
    mstatus_v[63] = (s_fs == 2'b11);
    sstatus_v = mstatus_v & 64'h8000_0003_000D_E762;   // SD UXL MXR SUM XS FS VS SPP UBE SPIE SIE
    mip_v = mip_r;
    mip_v[7]  = mtip;
    mip_v[3]  = msip;
    mip_v[11] = meip;
    mip_v[9]  = mip_r[9] | seip;
  end

  // ---------------------------------------------------------------- read
  logic        exists;
  logic [63:0] rd;
  // Simulation-only co-simulation mode (+cosim-counters): cycle/mcycle read
  // as instret, like Spike, so timing-dependent code compares bit-exactly.
  logic        cosim_ctr;
`ifdef KZ_TRACE
  initial cosim_ctr = $test$plusargs("cosim-counters");
`else
  assign cosim_ctr = 1'b0;
`endif
  always_comb begin
    exists = 1'b1;
    rd = '0;
    casez (c_addr)
      12'h001: rd = {59'd0, fflags};
      12'h002: rd = {61'd0, frm_r};
      12'h003: rd = {56'd0, frm_r, fflags};
      12'hC00: rd = cosim_ctr ? minstret : mcycle;
      12'hC01: rd = mtime;
      12'hC02: rd = minstret;
      12'b1100_000?_????: rd = '0;      // hpmcounter3..31 (C03..C1F)
      12'h100: rd = sstatus_v;
      12'h104: rd = mie_r & mideleg;
      12'h105: rd = stvec;
      12'h106: rd = {32'd0, scounteren};
      12'h10A: rd = senvcfg;
      12'h140: rd = sscratch;
      12'h141: rd = HAS_C ? sepc : {sepc[63:2], 2'b00};
      12'h142: rd = scause;
      12'h143: rd = stval;
      12'h144: rd = mip_v & mideleg;
      12'h180: rd = satp;
      12'hF11, 12'hF12, 12'hF13, 12'hF15: rd = '0;  // mvendorid marchid mimpid mconfigptr
      12'hF14: rd = 64'(hartid);                    // mhartid
      12'h300: rd = mstatus_v;
      12'h301: rd = MISA_IMPL;
      12'h302: rd = medeleg;
      12'h303: rd = mideleg;
      12'h304: rd = mie_r;
      12'h305: rd = mtvec;
      12'h306: rd = {32'd0, mcounteren};
      12'h30A: rd = menvcfg;
      12'h320: rd = {32'd0, mcountinhibit};
      12'h340: rd = mscratch;
      12'h341: rd = HAS_C ? mepc : {mepc[63:2], 2'b00};   // IALIGN=32 without C
      12'h342: rd = mcause;
      12'h343: rd = mtval;
      12'h344: rd = mip_v;
      12'h3A0: for (int i = 0; i < 8; i++)  if (i < PMP_N) rd[8*i +: 8] = pmp_cfg_r[i];         // pmpcfg0
      12'h3A2: for (int i = 8; i < 16; i++) if (i < PMP_N) rd[8*(i-8) +: 8] = pmp_cfg_r[i];     // pmpcfg2
      12'b0011_1011_????: if (int'(c_addr[3:0]) < PMP_N) rd = {10'd0, pmp_addr_r[c_addr[3:0]]}; // pmpaddr0..15
      12'b0011_1100_????, 12'b0011_1101_????, 12'b0011_1110_????: rd = '0; // pmpaddr16..63
      12'b0011_1010_????: begin rd = '0; exists = !c_addr[0]; end       // pmpcfg (even only)
      12'hB00: rd = cosim_ctr ? minstret : mcycle;
      12'hB02: rd = minstret;
      12'b1011_000?_????: rd = '0;      // mhpmcounter3..31
      12'b0011_001?_????: rd = '0;      // mhpmevent3..31 (0x323..0x33F)
      default: exists = 1'b0;
    endcase
    if (c_addr == 12'h320 || c_addr == 12'h321 || c_addr == 12'h322) exists = (c_addr == 12'h320);
    // CSRs of extensions / modes that are not built
    if (!HAS_S && (c_addr[9:8] == 2'b01 || c_addr == 12'h302 || c_addr == 12'h303)) exists = 1'b0;
    if (!HAS_F && (c_addr == 12'h001 || c_addr == 12'h002 || c_addr == 12'h003)) exists = 1'b0;
    if (!HAS_U && c_addr == 12'h306) exists = 1'b0;       // mcounteren needs U
  end

  // ---------------------------------------------------------------- legality
  always_comb begin
    logic is_fp_csr, is_counter;
    c_illegal = 1'b0;
    is_fp_csr  = (c_addr == 12'h001) || (c_addr == 12'h002) || (c_addr == 12'h003);
    is_counter = (c_addr[11:5] == 7'b1100_000);
    if (!exists) c_illegal = 1'b1;
    if (c_addr[9:8] > prv) c_illegal = 1'b1;
    if (c_we && c_addr[11:10] == 2'b11) c_illegal = 1'b1;
    if (is_fp_csr && s_fs == 2'b00) c_illegal = 1'b1;
    if (c_addr == 12'h180 && prv == PRIV_S && s_tvm) c_illegal = 1'b1;
    if (is_counter) begin
      if (prv < PRIV_M && !mcounteren[c_addr[4:0]]) c_illegal = 1'b1;
      if (HAS_S && prv == PRIV_U && !scounteren[c_addr[4:0]]) c_illegal = 1'b1;   // no S: mcounteren only
    end
  end

  logic [63:0] wval;
  always_comb begin
    unique case (c_op)
      2'd1:    wval = c_src;
      2'd2:    wval = rd | c_src;
      2'd3:    wval = rd & ~c_src;
      default: wval = rd;
    endcase
  end
  assign c_rdata = rd;

  // ---------------------------------------------------------------- interrupts
  always_comb begin
    logic [63:0] pend, m_en, s_en;
    logic m_glob, s_glob;
    pend   = mip_v & mie_r;
    irq_pend_local = pend != '0;
    m_glob = (prv < PRIV_M) || mie;
    s_glob = (prv < PRIV_S) || (prv == PRIV_S && sie);
    m_en   = m_glob ? (pend & ~mideleg) : '0;
    s_en   = s_glob ? (pend &  mideleg) : '0;
    irq_take = 1'b0;
    irq_code = '0;
    // priority: MEI MSI MTI SEI SSI STI
    if      (m_en[11]) begin irq_take = 1; irq_code = 6'd11; end
    else if (m_en[3])  begin irq_take = 1; irq_code = 6'd3;  end
    else if (m_en[7])  begin irq_take = 1; irq_code = 6'd7;  end
    else if (m_en[9])  begin irq_take = 1; irq_code = 6'd9;  end
    else if (m_en[1])  begin irq_take = 1; irq_code = 6'd1;  end
    else if (m_en[5])  begin irq_take = 1; irq_code = 6'd5;  end
    else if (s_en[9])  begin irq_take = 1; irq_code = 6'd9;  end
    else if (s_en[1])  begin irq_take = 1; irq_code = 6'd1;  end
    else if (s_en[5])  begin irq_take = 1; irq_code = 6'd5;  end
  end

  // ---------------------------------------------------------------- trap target
  logic to_s;
  always_comb begin
    to_s = (prv <= PRIV_S) && (t_irq ? mideleg[t_code] : medeleg[t_code]);
    if (to_s) t_pc = {stvec[63:2], 2'b00} + ((stvec[0] && t_irq) ? {56'd0, t_code, 2'b00} : 64'd0);
    else      t_pc = {mtvec[63:2], 2'b00} + ((mtvec[0] && t_irq) ? {56'd0, t_code, 2'b00} : 64'd0);
    x_pc = mret ? mepc : sepc;
    if (!HAS_C) x_pc[1] = 1'b0;
  end

  // MPP / SPP legalisation (as Spike): no U -> M; reserved 2 or S without S -> U
  function automatic logic [1:0] legal_priv(input logic [1:0] p);
    if (!HAS_U) return PRIV_M;
    return (p == 2'd2 || (p == PRIV_S && !HAS_S)) ? PRIV_U : p;
  endfunction

  // ---------------------------------------------------------------- sequential
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      prv <= PRIV_M;
      sie <= 0; mie <= 0; spie <= 0; mpie <= 0; spp <= 0; s_mprv <= 0; s_sum <= 0; s_mxr <= 0;
      s_tvm <= 0; s_tw <= 0; s_tsr <= 0; s_mpp <= HAS_U ? 2'b00 : PRIV_M; s_fs <= 2'b00;
      medeleg <= '0; mideleg <= '0; mie_r <= '0; mip_r <= '0;
      mtvec <= '0; stvec <= '0; mscratch <= '0; sscratch <= '0; mepc <= '0; sepc <= '0;
      mcause <= '0; scause <= '0; mtval <= '0; stval <= '0; satp <= '0;
      mcounteren <= '0; scounteren <= '0; mcountinhibit <= '0; menvcfg <= '0; senvcfg <= '0;
      mcycle <= '0; minstret <= '0; fflags <= '0; frm_r <= '0;
    end else begin
      // counters
      if (!mcountinhibit[0]) mcycle <= mcycle + 64'd1;
      if (!mcountinhibit[2]) minstret <= minstret + 64'(n_retire);
      // FP state from retiring instructions
      if (fflags_acc != 0) fflags <= fflags | fflags_acc;
      if (fs_dirty || fflags_acc != 0) s_fs <= 2'b11;

      if (t_valid) begin
        if (to_s) begin
          scause <= {t_irq, 57'd0, t_code};
          sepc   <= t_epc;
          stval  <= t_tval;
          spp    <= prv[0];
          spie   <= sie;
          sie    <= 1'b0;
          prv    <= PRIV_S;
        end else begin
          mcause <= {t_irq, 57'd0, t_code};
          mepc   <= t_epc;
          mtval  <= t_tval;
          s_mpp  <= prv;
          mpie   <= mie;
          mie    <= 1'b0;
          prv    <= PRIV_M;
        end
      end else if (mret) begin
        prv  <= s_mpp;
        mie  <= mpie;
        mpie <= 1'b1;
        s_mpp <= HAS_U ? PRIV_U : PRIV_M;          // least-privileged supported mode
        if (s_mpp != PRIV_M) s_mprv <= 1'b0;
      end else if (sret) begin
        prv  <= {1'b0, spp};
        sie  <= spie;
        spie <= 1'b1;
        spp  <= 1'b0;
        s_mprv <= 1'b0;
      end else if (c_valid && c_we && !c_illegal) begin
        unique case (c_addr)
          12'h001: begin fflags <= wval[4:0]; s_fs <= 2'b11; end
          12'h002: begin frm_r <= wval[2:0]; s_fs <= 2'b11; end
          12'h003: begin fflags <= wval[4:0]; frm_r <= wval[7:5]; s_fs <= 2'b11; end
          12'h300, 12'h100: begin
            logic m;
            m = (c_addr == 12'h300);
            // fields of modes / extensions that are not built stay 0
            sie  <= HAS_S && wval[1];
            spie <= HAS_S && wval[5];
            spp  <= HAS_S && wval[8];
            s_fs <= (HAS_S || HAS_F) ? wval[14:13] : 2'b00;
            s_sum <= HAS_S && wval[18];
            s_mxr <= HAS_S && wval[19];
            if (m) begin
              mie   <= wval[3];
              mpie  <= wval[7];
              s_mpp <= legal_priv(wval[12:11]);
              s_mprv <= HAS_U && wval[17];
              s_tvm <= HAS_S && wval[20];
              s_tw  <= HAS_U && wval[21];
              s_tsr <= HAS_S && wval[22];
            end
          end
          12'h302: medeleg <= wval & MEDELEG_MASK;
          12'h303: mideleg <= wval & MIDELEG_MASK;
          12'h304: mie_r   <= wval & MIE_MASK & (HAS_S ? 64'hAAA : 64'h888);
          12'h104: mie_r   <= (mie_r & ~mideleg) | (wval & mideleg & SIE_MASK);
          12'h344: if (HAS_S) mip_r <= (mip_r & ~64'h222) | (wval & 64'h222);
          12'h144: mip_r   <= (mip_r & ~(mideleg & 64'h2)) | (wval & mideleg & 64'h2);
          12'h305: mtvec   <= (wval[1:0] >= 2'd2) ? {wval[63:2], 2'b00} : wval;
          12'h105: stvec   <= (wval[1:0] >= 2'd2) ? {wval[63:2], 2'b00} : wval;
          12'h306: mcounteren <= wval[31:0];
          12'h106: scounteren <= wval[31:0];
          12'h320: mcountinhibit <= wval[31:0] & 32'h0000_0005;
          12'h30A: menvcfg <= wval & 64'h1;
          12'h10A: senvcfg <= wval & 64'h1;
          12'h340: mscratch <= wval;
          12'h140: sscratch <= wval;
          12'h341: mepc <= {wval[63:1], 1'b0};
          12'h141: sepc <= {wval[63:1], 1'b0};
          12'h342: mcause <= wval;
          12'h142: scause <= wval;
          12'h343: mtval <= wval;
          12'h143: stval <= wval;
          12'h180: if (wval[63:60] == 4'd0 || wval[63:60] == 4'd8) satp <= {wval[63:60], wval[59:44], wval[43:0]};
          12'hB00: mcycle <= wval;
          12'hB02: minstret <= wval;
          default: ;
        endcase
      end
    end
  end
endmodule
