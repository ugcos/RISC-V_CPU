// Linux M4 copy of sim/soc_model/ddr_v5_model.v (HMIC stand-in, same AXI protocol checks and timing) with sparse
// storage: an associative array of 256-bit lines over the full 1 GiB HMIC address space (unwritten lines read 0),
// and a backdoor poke(byte_addr, word) task for preloading Linux images. Compile instead of ddr_v5_model.v.
module GTP_INBUFDS(output O, input I, input IB);
    assign O = I;
endmodule

// ---------------------------------------------------------------------------
// V5 behavioural stand-in for the encrypted HMIC_S v1.15 instance (same ports).
// 32 MiB, up to QD outstanding reads and writes (in order, ID 0), fixed read
// latency + random ARREADY/AWREADY/WREADY/RVALID stalls (plusargs ddr_seed,
// ddr_stall pct). Protocol checks (fatal): SIZE=5, INCR, no 4 KiB crossing,
// RREADY low while RVALID, W without AW, address beyond the model.
// Bandwidth numbers from this model are NOT DDR measurements.
// ---------------------------------------------------------------------------
module ddr3_100pro_v115(
    input ref_clk, input resetn, output reg core_clk,
    output reg pll_lock, output phy_pll_lock, output gpll_lock, output rst_gpll_lock,
    output reg ddrphy_cpd_lock, output reg ddr_init_done,
    input [29:0] axi_araddr, input [7:0] axi_arlen, input [2:0] axi_arsize, input [1:0] axi_arburst,
    input axi_arvalid, output reg axi_arready,
    output reg [255:0] axi_rdata, output [1:0] axi_rresp, output reg axi_rlast, output reg axi_rvalid,
    input axi_rready,
    input [29:0] axi_awaddr, input [7:0] axi_awlen, input [2:0] axi_awsize, input [1:0] axi_awburst,
    input axi_awvalid, output reg axi_awready,
    input [255:0] axi_wdata, input [31:0] axi_wstrb, input axi_wlast, input axi_wvalid, output reg axi_wready,
    output [1:0] axi_bresp, output reg axi_bvalid, input axi_bready,
    input [7:0] axi_arid, input [7:0] axi_awid, output reg [7:0] axi_rid, output reg [7:0] axi_bid,
    input apb_clk, apb_rst_n, apb_sel, apb_enable, input [7:0] apb_addr, input apb_write,
    input [15:0] apb_wdata, output apb_ready, output [15:0] apb_rdata,
    output mem_cs_n,mem_rst_n,mem_ck,mem_ck_n,mem_cke,mem_ras_n,mem_cas_n,mem_we_n,mem_odt,
    output [14:0] mem_a, output [2:0] mem_ba,
    inout [3:0] mem_dqs, inout [3:0] mem_dqs_n, inout [31:0] mem_dq, output [3:0] mem_dm,
    input dbg_gate_start, dbg_cpd_start, dbg_ddrphy_rst_n, dbg_gpll_scan_rst, samp_position_dyn_adj,
    input [31:0] init_samp_position_even, init_samp_position_odd,
    input wrcal_position_dyn_adj, input [31:0] init_wrcal_position,
    input force_read_clk_ctrl, input [15:0] init_slip_step, input [11:0] init_read_clk_ctrl,
    input debug_cpd_offset_adj, debug_cpd_offset_dir, input [9:0] debug_cpd_offset,
    input ck_dly_en, input [7:0] init_ck_dly_step,
    output reg dbg_ddrphy_init_fail, output align_error,
    output [33:0] debug_calib_ctrl, output [31:0] dbg_slice_status, output [87:0] dbg_slice_state,
    output [31:0] debug_data, output [1:0] dbg_dll_upd_state, output [7:0] debug_gpll_dps_phase,
    output [2:0] dbg_rst_dps_state, output [5:0] dbg_tran_err_rst_cnt,
    output [5:0] debug_dps_cnt_dir0, debug_dps_cnt_dir1, output [7:0] ck_dly_set_bin,
    output [3:0] debug_rst_state, debug_cpd_state
);
    parameter LINES_AW=20;           // 2^20 lines x 32 B = 32 MiB
    parameter QD=8, RLAT=24, BLAT=12;
    integer stall_pct=0, seed=1, alias_bits=0;
    initial begin
        if(!$value$plusargs("ddr_seed=%d", seed)) seed=1;
        if(!$value$plusargs("ddr_stall=%d", stall_pct)) stall_pct=0;
        // +ddr_alias_bits=N (negative tests of the capacity/alias self-test): every address folds modulo 2^N
        if(!$value$plusargs("ddr_alias_bits=%d", alias_bits)) alias_bits=0;
    end
    function [24:0] lidx; input [24:0] l; begin lidx = alias_bits > 5 ? l & ((25'd1 << (alias_bits - 5)) - 1) : l; end endfunction
    initial core_clk=0;
    always #5.333 core_clk=~core_clk;            // 93.75 MHz
    assign phy_pll_lock=pll_lock, gpll_lock=pll_lock, rst_gpll_lock=pll_lock;
    assign align_error=1'b0, axi_rresp=2'b00, axi_bresp=2'b00;
    assign {mem_cs_n,mem_rst_n,mem_ck,mem_ck_n,mem_cke,mem_ras_n,mem_cas_n,mem_we_n,mem_odt}=0;
    assign mem_a=0, mem_ba=0, mem_dm=0, apb_ready=0, apb_rdata=0;
    assign debug_calib_ctrl=0, dbg_slice_status=0, dbg_slice_state=0, debug_data=0;
    assign dbg_dll_upd_state=0, debug_gpll_dps_phase=0, dbg_rst_dps_state=0, dbg_tran_err_rst_cnt=0;
    assign debug_dps_cnt_dir0=0, debug_dps_cnt_dir1=0, ck_dly_set_bin=0, debug_rst_state=0, debug_cpd_state=0;
    integer seq;
    always @(posedge ref_clk or negedge resetn) begin
        if(!resetn) begin seq<=0; pll_lock<=0; ddrphy_cpd_lock<=0; ddr_init_done<=0; dbg_ddrphy_init_fail<=0; end
        else begin
            if(seq<100000) seq<=seq+1;
            pll_lock <= (seq>=300);
            ddrphy_cpd_lock <= (seq>=700);
            ddr_init_done <= (seq>=1500);
        end
    end
    reg [255:0] mem [int unsigned];
    integer i;
    function [255:0] rd_line; input [24:0] l; begin rd_line = mem.exists(lidx(l)) ? mem[lidx(l)] : 256'd0; end endfunction
    task poke; input [31:0] a; input [31:0] w; reg [255:0] v; begin
        v = rd_line(a[29:5]); v[a[4:2]*32 +: 32] = w; mem[lidx(a[29:5])] = v; end endtask
    // statistics visible to the testbench
    integer rd_beats=0, wr_beats=0, rready_viol=0, max_rd_out=0, max_wr_out=0, ar_n=0, aw_n=0;
    function stall; input dummy; begin stall=(stall_pct>0)&&(($random(seed)%100+100)%100<stall_pct); end endfunction
    task check_burst; input [29:0] a; input [7:0] len; input [2:0] sz; input [1:0] bt; input w;
        begin
            if(bt!=2'b01||sz!=3'd5||a[4:0]!=0) begin $display("MODEL: bad %s burst a=%h sz=%0d bt=%0d", w?"AW":"AR", a, sz, bt); $fatal(1); end
            if({1'b0,a[11:5]}+len>=9'd128) begin $display("MODEL: %s crosses 4 KiB a=%h len=%0d", w?"AW":"AR", a, len); $fatal(1); end
        end
    endtask
    // read side: AR queue, in-order service after RLAT cycles
    reg [29:0] arq_a [0:QD-1]; reg [7:0] arq_l [0:QD-1]; integer arq_t [0:QD-1];
    integer ar_wp=0, ar_rp=0, ar_n_q=0, cyc=0, r_beat=0;
    reg [29:0] awq_a [0:QD-1]; reg [7:0] awq_l [0:QD-1];
    integer aw_wp=0, aw_rp=0, aw_n_q=0, w_beat=0, b_pend=0;
    integer bq_t [0:QD-1]; integer b_wp=0, b_rp=0;
    always @(posedge core_clk or negedge resetn) begin
        if(!resetn) begin
            axi_arready<=0; axi_rvalid<=0; axi_rlast<=0; axi_rid<=0;
            axi_awready<=0; axi_wready<=0; axi_bvalid<=0; axi_bid<=0;
            ar_wp=0; ar_rp=0; ar_n_q=0; r_beat=0; aw_wp=0; aw_rp=0; aw_n_q=0; w_beat=0; b_wp=0; b_rp=0; b_pend=0;
        end else begin
            cyc=cyc+1;
            // ---- AR ----
            if(axi_arvalid&&axi_arready) begin
                check_burst(axi_araddr,axi_arlen,axi_arsize,axi_arburst,0);
                arq_a[ar_wp]=axi_araddr; arq_l[ar_wp]=axi_arlen; arq_t[ar_wp]=cyc+RLAT;
                ar_wp=(ar_wp+1)%QD; ar_n_q=ar_n_q+1; ar_n=ar_n+1;
                if(ar_n_q>max_rd_out) max_rd_out=ar_n_q;
            end
            axi_arready<=ddr_init_done && (ar_n_q<QD) && !stall(0);
            // ---- R ----
            if(axi_rvalid&&!axi_rready) rready_viol=rready_viol+1;
            if(axi_rvalid&&axi_rready) begin
                if(axi_rlast) begin ar_rp=(ar_rp+1)%QD; ar_n_q=ar_n_q-1; r_beat=0; end
                else r_beat=r_beat+1;
            end
            if((!axi_rvalid||axi_rready)) begin
                if(ar_n_q>0 && cyc>=arq_t[ar_rp] && !stall(0)
                   && !(axi_rvalid&&axi_rlast&&ar_n_q==0)) begin
                    axi_rvalid<=1; axi_rdata<=rd_line((arq_a[ar_rp]>>5)+r_beat);
                    axi_rlast<=(r_beat==arq_l[ar_rp]); rd_beats=rd_beats+1;
                end else begin axi_rvalid<=0; axi_rlast<=0; end
            end
            // ---- AW ----
            if(axi_awvalid&&axi_awready) begin
                check_burst(axi_awaddr,axi_awlen,axi_awsize,axi_awburst,1);
                awq_a[aw_wp]=axi_awaddr; awq_l[aw_wp]=axi_awlen;
                aw_wp=(aw_wp+1)%QD; aw_n_q=aw_n_q+1; aw_n=aw_n+1;
                if(aw_n_q+b_pend>max_wr_out) max_wr_out=aw_n_q+b_pend;
            end
            axi_awready<=ddr_init_done && (aw_n_q+b_pend<QD) && !stall(0);
            // ---- W ----
            if(axi_wvalid&&axi_wready) begin
                if(aw_n_q==0) begin $display("MODEL: W without AW"); $fatal(1); end
                begin : wr
                    reg [255:0] v; v = rd_line((awq_a[aw_rp]>>5)+w_beat);
                    for(i=0;i<32;i=i+1) if(axi_wstrb[i]) v[i*8+:8]=axi_wdata[i*8+:8];
                    mem[lidx((awq_a[aw_rp]>>5)+w_beat)] = v;
                end
                wr_beats=wr_beats+1;
                if(axi_wlast!=(w_beat==awq_l[aw_rp])) begin $display("MODEL: WLAST mismatch"); $fatal(1); end
                if(axi_wlast) begin
                    aw_rp=(aw_rp+1)%QD; aw_n_q=aw_n_q-1; w_beat=0;
                    bq_t[b_wp]=cyc+BLAT; b_wp=(b_wp+1)%QD; b_pend=b_pend+1;
                end else w_beat=w_beat+1;
            end
            axi_wready<=(aw_n_q>0) && !stall(0);
            // ---- B ----
            if(axi_bvalid&&axi_bready) begin axi_bvalid<=0; b_rp=(b_rp+1)%QD; b_pend=b_pend-1; end
            else if(!axi_bvalid && b_pend>0 && cyc>=bq_t[b_rp]) axi_bvalid<=1;
        end
    end
endmodule
