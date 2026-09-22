// Sv39 hardware page-table walker shared by ITLB and DTLB.
// Memory reads go through the D-cache (coherent with dirty PTE writes).
// A/D bits are not updated in hardware (Svade): the TLB user raises a page
// fault when A==0 or (store && D==0).
module kz_ptw
  import kz_pkg::*;
(
  input  logic        clk,
  input  logic        rst_n,
  input  logic        flush,
  input  logic [43:0] satp_ppn,
  // requesters (level sensitive, held until response)
  input  logic        i_req,
  input  logic [26:0] i_vpn,
  input  logic        d_req,
  input  logic [26:0] d_vpn,
  // response (one cycle)
  output logic        rsp_valid,
  output logic        rsp_is_d,
  output logic        rsp_pf,        // page fault
  output logic        rsp_af,        // access fault
  output logic [26:0] rsp_vpn,
  output logic [43:0] rsp_ppn,
  output logic [1:0]  rsp_level,
  output logic [7:0]  rsp_perm,
  // memory (via D-cache)
  output logic        m_req,
  output logic [63:0] m_addr,
  input  logic        m_gnt,
  input  logic        m_rvalid,
  input  logic [63:0] m_rdata
);
  typedef enum logic [2:0] { S_IDLE, S_REQ, S_WAIT, S_DRAIN, S_RESP } st_e;
  st_e         st;
  logic        is_d;
  logic [26:0] vpn;
  logic [1:0]  lvl;
  logic [63:0] addr;
  logic        pf, af;
  logic [63:0] pte;

  assign m_req  = (st == S_REQ);
  assign m_addr = addr;

  assign rsp_valid = (st == S_RESP) && !flush;
  assign rsp_is_d  = is_d;
  assign rsp_pf    = pf;
  assign rsp_af    = af;
  assign rsp_vpn   = vpn;
  assign rsp_ppn   = pte[53:10];
  assign rsp_level = lvl;
  assign rsp_perm  = pte[7:0];

  function automatic logic [8:0] vpn_part(input logic [26:0] v, input logic [1:0] l);
    case (l) 2'd2: return v[26:18]; 2'd1: return v[17:9]; default: return v[8:0]; endcase
  endfunction

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st <= S_IDLE; is_d <= 1'b0; vpn <= '0; lvl <= '0; addr <= '0; pf <= 1'b0; af <= 1'b0; pte <= '0;
    end else begin
      unique case (st)
        S_IDLE: begin
          if (!flush && (d_req || i_req)) begin
            is_d <= d_req;
            vpn  <= d_req ? d_vpn : i_vpn;
            lvl  <= 2'd2;
            addr <= {8'd0, satp_ppn, 12'd0} + {52'd0, vpn_part(d_req ? d_vpn : i_vpn, 2'd2), 3'b000};
            pf <= 1'b0; af <= 1'b0;
            st <= S_REQ;
          end
        end
        S_REQ: begin
          if (flush) st <= S_IDLE;
          else if (!is_dram(addr)) begin
            af <= 1'b1; st <= S_RESP;
          end else if (m_gnt) st <= S_WAIT;
        end
        S_WAIT: begin
          if (m_rvalid) begin
            logic [63:0] d;
            d = m_rdata;
            pte <= d;
            if (flush) st <= S_IDLE;
            else if (!d[0] || (!d[1] && d[2]) || (d[63:54] != 10'd0)) begin
              pf <= 1'b1; st <= S_RESP;
            end else if (d[1] || d[3]) begin
              // leaf: check superpage alignment
              if ((lvl == 2'd2 && d[27:10] != 18'd0) || (lvl == 2'd1 && d[18:10] != 9'd0)) pf <= 1'b1;
              st <= S_RESP;
            end else begin
              // pointer to next level
              if (lvl == 2'd0 || d[7] || d[6] || d[4]) begin
                pf <= 1'b1; st <= S_RESP;
              end else begin
                lvl  <= lvl - 2'd1;
                addr <= {8'd0, d[53:10], 12'd0} + {52'd0, vpn_part(vpn, lvl - 2'd1), 3'b000};
                st   <= S_REQ;
              end
            end
          end else if (flush) st <= S_DRAIN;
        end
        S_DRAIN: if (m_rvalid) st <= S_IDLE;
        S_RESP:  st <= S_IDLE;
        default: st <= S_IDLE;
      endcase
    end
  end
endmodule
