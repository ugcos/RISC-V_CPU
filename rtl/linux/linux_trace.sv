// Linux MMU debug trace (docs/linux/MMU_TRACE.md). Observation only: every tapped signal goes into a register
// first, nothing drives back into the CPU, cache or AXI. Three rings in on-chip RAM:
//   R  retirements (both lanes, VA, load/store data, masks) and traps (pc, cause, tval)
//   D  CPU D-port requests and responses (physical address, after the MMU; includes page-table walks)
//   A  completed CPU AXI transactions (one in flight, LEN 0)
// Filters: a lane is kept if retire_all, its pc is in [PC_LO, PC_HI) or it accesses memory in [WIN_LO, WIN_HI);
// D/A events are kept if *_all or their address is in the window (a D response follows its request's owner).
// Trigger (TRIG mode bits): 0 next_pc == VAL, 1 pc == VAL, 2 memory word address == VAL, 3 trap with
// cause == CAUSE and tval == VAL. POST cycles after the trigger all rings freeze. A CPU reset (KEY0) also freezes
// them when CTRL[1] is set and the CPU has run since arming. Only the cold reset (PLL lock) clears this block.
// Registers (byte offsets, reached through soc_ctrl 0x40-0x80; writes are whole words):
//   40 CTRL  rw  [0] enable [1] freeze on CPU reset [2] retire_all [3] d_all [4] a_all [5] record traps;
//                writing [31] = 1 re-arms (pointers, wrap, trigger and freeze state cleared)
//   44 TRIG  48 TRIG_VAL  4C TRIG_CAUSE  50 POST  54 WIN_LO  58 WIN_HI  5C PC_LO  60 PC_HI          rw
//   64 STATUS ro [0] recording [1] triggered [2] frozen [3] frozen by CPU reset [4] R wrapped [5] D wrapped
//                [6] A wrapped [15:8] log2(Depth) [31:16] 16'h5452
//   68 R_PTR 6C D_PTR 70 A_PTR (next write index)  74 TRIG_TS  78 NOW (cycle counter)               ro
//   7C RD_SEL rw [31:30] ring (0 R, 1 D, 2 A) [25:5] entry [4:0] word;  80 RD_DATA ro (2 cycles after RD_SEL)
// Row words: R 0 ts, 1 flags, 2-7 lane 0 {pc, insn, value, addr, rdata, wdata}, 8-13 lane 1, 14 trap pc,
//   15 trap cause, 16 trap tval; flags [0] lane 0 [1] lane 1 [2] trap [3] trigger [8:4] rd0 [13:9] rd1
//   [17:14] rmask0 [21:18] wmask0 [25:22] rmask1 [29:26] wmask1.
//   D 0 ts, 1 req addr, 2 req wdata, 3 rsp data, 4 flags [0] req [1] rsp [2] write [6:3] mask [9:7] req owner
//   [12:10] rsp owner [13] rsp error.   A 0 ts, 1 addr, 2 data, 3 flags [0] write [4:1] wstrb [6:5] resp [10:7] id.
module linux_trace import cpu_types_pkg::*; #(
    parameter integer AddrBits = 11,
    parameter logic [31:0] DefCtrl = 32'h23, DefTrig = 32'h9, DefTrigVal = 32'h0, DefTrigCause = 32'd12,
    parameter logic [31:0] DefPost = 32'd256, DefWinLo = 32'h0, DefWinHi = 32'h0, DefPcLo = 32'h0, DefPcHi = 32'h0
) (
    input wire clk_i, cold_rst_i, cpu_rst_i,
    input retirement_t retire_i [2],
    input wire trap_i, input wire [31:0] trap_pc_i, trap_cause_i, trap_tval_i,
    input wire d_req_i, d_write_i, input wire [3:0] d_mask_i, input wire [2:0] d_owner_i,
    input wire [31:0] d_addr_i, d_wdata_i,
    input wire d_rsp_i, d_error_i, input wire [2:0] d_rsp_owner_i, input wire [31:0] d_rdata_i,
    input wire aw_fire_i, w_fire_i, b_fire_i, ar_fire_i, r_fire_i,
    input wire [31:0] awaddr_i, wdata_i, araddr_i, rdata_i, input wire [3:0] wstrb_i, awid_i, arid_i,
    input wire [1:0] bresp_i, rresp_i,
    input wire reg_we_i, input wire [7:0] reg_waddr_i, input wire [31:0] reg_wdata_i,
    input wire [7:0] reg_raddr_i, output logic [31:0] reg_rdata_o
);
    localparam integer Depth = 1 << AddrBits;
    // ---------------- stage 1: register every tapped signal ----------------
    retirement_t s_ret [2];
    logic s_trap, s_dreq, s_dwr, s_drsp, s_derr, s_aw, s_w, s_b, s_ar, s_r, s_crst;
    logic [31:0] s_tpc, s_tcause, s_ttval, s_daddr, s_dwdata, s_drdata, s_awaddr, s_wdata, s_araddr, s_rdata;
    logic [3:0] s_dmask, s_wstrb, s_awid, s_arid;
    logic [2:0] s_downer, s_drowner;
    logic [1:0] s_bresp, s_rresp;
    always_ff @(posedge clk_i) begin
        s_ret <= retire_i;
        s_trap <= trap_i; s_tpc <= trap_pc_i; s_tcause <= trap_cause_i; s_ttval <= trap_tval_i;
        s_dreq <= d_req_i; s_dwr <= d_write_i; s_dmask <= d_mask_i; s_downer <= d_owner_i;
        s_daddr <= d_addr_i; s_dwdata <= d_wdata_i;
        s_drsp <= d_rsp_i; s_derr <= d_error_i; s_drowner <= d_rsp_owner_i; s_drdata <= d_rdata_i;
        s_aw <= aw_fire_i; s_w <= w_fire_i; s_b <= b_fire_i; s_ar <= ar_fire_i; s_r <= r_fire_i;
        s_awaddr <= awaddr_i; s_wdata <= wdata_i; s_araddr <= araddr_i; s_rdata <= rdata_i;
        s_wstrb <= wstrb_i; s_awid <= awid_i; s_arid <= arid_i; s_bresp <= bresp_i; s_rresp <= rresp_i;
        s_crst <= cpu_rst_i;
    end
    // ---------------- configuration and state (cold reset only) ----------------
    logic [31:0] ctrl_q, trig_q, tval_q, tcause_q, post_q, wlo_q, whi_q, plo_q, phi_q, rdsel_q, trig_ts_q, now_q;
    logic [31:0] post_cnt_q;
    logic triggered_q, frozen_q, frz_rst_q, ran_q;
    logic [AddrBits-1:0] rp_q, dp_q, ap_q;
    logic rwrap_q, dwrap_q, awrap_q;
    wire rec = ctrl_q[0] && !frozen_q;
    function automatic logic in_win(input logic [31:0] a);
        return a >= wlo_q && a < whi_q;
    endfunction
    // ---------------- stage 2: filter, trigger, row build ----------------
    logic [1:0] keep;
    logic hit;
    always_comb begin
        hit = 0;
        for (int n = 0; n < 2; n++) begin
            keep[n] = s_ret[n].valid && (ctrl_q[2] || (s_ret[n].pc >= plo_q && s_ret[n].pc < phi_q) ||
                      ((s_ret[n].mem_rmask != 0 || s_ret[n].mem_wmask != 0) && in_win(s_ret[n].mem_addr)));
            if (s_ret[n].valid && ((trig_q[0] && s_ret[n].next_pc == tval_q) || (trig_q[1] && s_ret[n].pc == tval_q) ||
                (trig_q[2] && (s_ret[n].mem_rmask != 0 || s_ret[n].mem_wmask != 0) &&
                 s_ret[n].mem_addr[31:2] == tval_q[31:2]))) hit = 1;
        end
        if (trig_q[3] && s_trap && s_tcause == tcause_q && s_ttval == tval_q) hit = 1;
    end
    wire trap_keep = s_trap && ctrl_q[5];
    wire fire = rec && !triggered_q && hit;
    wire r_we = rec && (keep != 0 || trap_keep || fire);
    wire [543:0] r_row = {s_ttval, s_tcause, s_tpc,
        s_ret[1].mem_wdata, s_ret[1].mem_rdata, s_ret[1].mem_addr, s_ret[1].value, s_ret[1].insn, s_ret[1].pc,
        s_ret[0].mem_wdata, s_ret[0].mem_rdata, s_ret[0].mem_addr, s_ret[0].value, s_ret[0].insn, s_ret[0].pc,
        2'b0, s_ret[1].mem_wmask, s_ret[1].mem_rmask, s_ret[0].mem_wmask, s_ret[0].mem_rmask,
        s_ret[1].rd, s_ret[0].rd, fire, s_trap, keep, now_q};
    logic [7:0] dsel_q;                         // owner -> request was kept
    wire d_req_keep = s_dreq && (ctrl_q[3] || in_win(s_daddr));
    wire d_rsp_keep = s_drsp && (ctrl_q[3] || dsel_q[s_drowner]);
    wire d_we = rec && (d_req_keep || d_rsp_keep);
    wire [159:0] d_row = {18'b0, s_derr, s_drowner, s_downer, s_dmask, s_dwr, d_rsp_keep, d_req_keep,
                          s_drdata, s_dwdata, s_daddr, now_q};
    logic [31:0] a_addr_q, a_wdata_q;
    logic [3:0] a_strb_q, a_id_q;
    logic a_write_q;
    wire a_done = s_b || s_r;
    wire a_we = rec && a_done && (ctrl_q[4] || in_win(a_addr_q));
    wire [127:0] a_row = {21'b0, a_id_q, s_b ? s_bresp : s_rresp, a_strb_q, a_write_q,
                          s_b ? a_wdata_q : s_rdata, a_addr_q, now_q};
    // ---------------- stage 3: RAM writes ----------------
    (* syn_ramstyle = "block_ram" *) logic [543:0] r_mem [Depth];
    (* syn_ramstyle = "block_ram" *) logic [159:0] d_mem [Depth];
    (* syn_ramstyle = "block_ram" *) logic [127:0] a_mem [Depth];
    logic r_we_q, d_we_q, a_we_q;
    logic [543:0] r_row_q;
    logic [159:0] d_row_q;
    logic [127:0] a_row_q;
    logic [AddrBits-1:0] r_wa_q, d_wa_q, a_wa_q;
    always_ff @(posedge clk_i) begin
        r_we_q <= r_we; d_we_q <= d_we; a_we_q <= a_we;
        r_row_q <= r_row; d_row_q <= d_row; a_row_q <= a_row;
        r_wa_q <= rp_q; d_wa_q <= dp_q; a_wa_q <= ap_q;
        if (r_we_q) r_mem[r_wa_q] <= r_row_q;
        if (d_we_q) d_mem[d_wa_q] <= d_row_q;
        if (a_we_q) a_mem[a_wa_q] <= a_row_q;
    end
    // ---------------- read port ----------------
    logic [543:0] r_rd_q;
    logic [159:0] d_rd_q;
    logic [127:0] a_rd_q;
    logic [31:0] rd_data_q;
    wire [AddrBits-1:0] rd_idx = rdsel_q[AddrBits+4:5];
    always_ff @(posedge clk_i) begin
        r_rd_q <= r_mem[rd_idx];
        d_rd_q <= d_mem[rd_idx];
        a_rd_q <= a_mem[rd_idx];
        case (rdsel_q[31:30])
            2'd0: rd_data_q <= rdsel_q[4:0] < 17 ? r_rd_q[rdsel_q[4:0]*32 +: 32] : 32'b0;
            2'd1: rd_data_q <= rdsel_q[4:0] < 5 ? d_rd_q[rdsel_q[2:0]*32 +: 32] : 32'b0;
            2'd2: rd_data_q <= rdsel_q[4:0] < 4 ? a_rd_q[rdsel_q[1:0]*32 +: 32] : 32'b0;
            default: rd_data_q <= 0;
        endcase
    end
    always_comb begin
        case (reg_raddr_i)
            8'h40: reg_rdata_o = ctrl_q;
            8'h44: reg_rdata_o = trig_q;
            8'h48: reg_rdata_o = tval_q;
            8'h4c: reg_rdata_o = tcause_q;
            8'h50: reg_rdata_o = post_q;
            8'h54: reg_rdata_o = wlo_q;
            8'h58: reg_rdata_o = whi_q;
            8'h5c: reg_rdata_o = plo_q;
            8'h60: reg_rdata_o = phi_q;
            8'h64: reg_rdata_o = {16'h5452, 8'(AddrBits), 1'b0, awrap_q, dwrap_q, rwrap_q, frz_rst_q, frozen_q,
                                  triggered_q, rec};
            8'h68: reg_rdata_o = 32'(rp_q);
            8'h6c: reg_rdata_o = 32'(dp_q);
            8'h70: reg_rdata_o = 32'(ap_q);
            8'h74: reg_rdata_o = trig_ts_q;
            8'h78: reg_rdata_o = now_q;
            8'h7c: reg_rdata_o = rdsel_q;
            8'h80: reg_rdata_o = rd_data_q;
            default: reg_rdata_o = 0;
        endcase
    end
    // ---------------- state ----------------
    always_ff @(posedge clk_i) begin
        if (cold_rst_i) begin
            ctrl_q <= DefCtrl; trig_q <= DefTrig; tval_q <= DefTrigVal; tcause_q <= DefTrigCause; post_q <= DefPost;
            wlo_q <= DefWinLo; whi_q <= DefWinHi; plo_q <= DefPcLo; phi_q <= DefPcHi; rdsel_q <= 0;
            trig_ts_q <= 0; now_q <= 0; post_cnt_q <= 0;
            triggered_q <= 0; frozen_q <= 0; frz_rst_q <= 0; ran_q <= 0;
            rp_q <= 0; dp_q <= 0; ap_q <= 0; rwrap_q <= 0; dwrap_q <= 0; awrap_q <= 0; dsel_q <= 0;
            a_addr_q <= 0; a_wdata_q <= 0; a_strb_q <= 0; a_id_q <= 0; a_write_q <= 0;
        end else begin
            now_q <= now_q + 1'b1;
            if (s_aw) begin a_addr_q <= s_awaddr; a_id_q <= s_awid; a_write_q <= 1; end
            if (s_w) begin a_wdata_q <= s_wdata; a_strb_q <= s_wstrb; end
            if (s_ar) begin a_addr_q <= s_araddr; a_id_q <= s_arid; a_write_q <= 0; a_strb_q <= 0; end
            if (s_dreq) dsel_q[s_downer] <= ctrl_q[3] || in_win(s_daddr);
            if (r_we) begin rp_q <= rp_q + 1'b1; if (&rp_q) rwrap_q <= 1; end
            if (d_we) begin dp_q <= dp_q + 1'b1; if (&dp_q) dwrap_q <= 1; end
            if (a_we) begin ap_q <= ap_q + 1'b1; if (&ap_q) awrap_q <= 1; end
            if (!s_crst) ran_q <= 1;
            if (fire) begin triggered_q <= 1; trig_ts_q <= now_q; post_cnt_q <= post_q; end
            else if (triggered_q && !frozen_q) begin
                if (post_cnt_q == 0) frozen_q <= 1;
                else post_cnt_q <= post_cnt_q - 1'b1;
            end
            if (rec && ctrl_q[1] && ran_q && s_crst) begin frozen_q <= 1; frz_rst_q <= 1; end
            if (reg_we_i) case (reg_waddr_i)
                8'h40: begin
                    ctrl_q <= {1'b0, reg_wdata_i[30:0]};
                    if (reg_wdata_i[31]) begin
                        triggered_q <= 0; frozen_q <= 0; frz_rst_q <= 0; ran_q <= 0; post_cnt_q <= 0;
                        rp_q <= 0; dp_q <= 0; ap_q <= 0; rwrap_q <= 0; dwrap_q <= 0; awrap_q <= 0; dsel_q <= 0;
                    end
                end
                8'h44: trig_q <= reg_wdata_i;
                8'h48: tval_q <= reg_wdata_i;
                8'h4c: tcause_q <= reg_wdata_i;
                8'h50: post_q <= reg_wdata_i;
                8'h54: wlo_q <= reg_wdata_i;
                8'h58: whi_q <= reg_wdata_i;
                8'h5c: plo_q <= reg_wdata_i;
                8'h60: phi_q <= reg_wdata_i;
                8'h7c: rdsel_q <= reg_wdata_i;
                default: ;
            endcase
        end
    end
endmodule
