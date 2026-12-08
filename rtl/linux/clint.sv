// Linux SoC CLINT (riscv,clint0 / sifive,clint0 register layout, one hart), AXI4-Lite slave in
// the style of soc_ctrl: one transaction at a time, word accesses only (WSTRB=F, aligned),
// anything else answers SLVERR; unmapped offsets read 0 / ignore writes with OKAY.
//   +0x0000 msip      bit 0 -> msip_o (machine software interrupt)
//   +0x4000 mtimecmp  low word,  +0x4004 high word
//   +0xBFF8 mtime     low word,  +0xBFFC high word (writable)
// mtip_o = mtime >= mtimecmp (unsigned 64-bit). mtime counts every TickDivider clocks;
// time_o feeds the CPU time CSR so rdtime and the CLINT agree. mtimecmp resets to all ones,
// so no timer interrupt is pending before software programs it. RV32 Linux writes mtimecmp
// low word then high word (io-64-nonatomic-lo-hi): an early MTIP between the two writes is
// possible and tolerated by the kernel's one-shot clockevent.
module clint #(parameter integer TickDivider = 1) (
    input wire clk_i, rst_i,
    input wire [31:0] s_awaddr, input wire s_awvalid, output wire s_awready,
    input wire [31:0] s_wdata, input wire [3:0] s_wstrb, input wire s_wvalid, output wire s_wready,
    output wire [1:0] s_bresp, output wire s_bvalid, input wire s_bready,
    input wire [31:0] s_araddr, input wire s_arvalid, output wire s_arready,
    output wire [31:0] s_rdata, output wire [1:0] s_rresp, output wire s_rvalid, input wire s_rready,
    output wire msip_o, mtip_o,
    output wire [63:0] time_o
);
    logic aw_have_q, w_have_q, rvalid_q, bvalid_q, msip_q;
    logic [31:0] awaddr_q, wdata_q, rdata_q;
    logic [3:0] wstrb_q;
    logic [1:0] rresp_q, bresp_q;
    logic [63:0] mtime_q, mtimecmp_q;
    integer tick_q;
    assign msip_o = msip_q;
    assign mtip_o = mtime_q >= mtimecmp_q;
    assign time_o = mtime_q;
    assign s_arready = !rst_i && !rvalid_q && !bvalid_q && !aw_have_q && !w_have_q;
    assign s_awready = !rst_i && !rvalid_q && !bvalid_q && !aw_have_q && !s_arvalid;
    assign s_wready = !rst_i && !rvalid_q && !bvalid_q && !w_have_q && !s_arvalid;
    assign s_rvalid = rvalid_q && !rst_i;
    assign s_rdata = rdata_q;
    assign s_rresp = rresp_q;
    assign s_bvalid = bvalid_q && !rst_i;
    assign s_bresp = bresp_q;
    wire aw_now = aw_have_q || (s_awvalid && s_awready);
    wire w_now = w_have_q || (s_wvalid && s_wready);
    wire [31:0] wa = aw_have_q ? awaddr_q : s_awaddr;
    wire [31:0] wd = w_have_q ? wdata_q : s_wdata;
    wire [3:0] ws = w_have_q ? wstrb_q : s_wstrb;
    wire do_write = aw_now && w_now && !bvalid_q && !rvalid_q;
    wire write_ok = ws == 4'hf && wa[1:0] == 0;
    wire [15:0] woff = wa[15:0];
    wire [15:0] roff = s_araddr[15:0];
    wire tick = tick_q == TickDivider - 1;
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            aw_have_q <= 0; w_have_q <= 0; rvalid_q <= 0; bvalid_q <= 0; msip_q <= 0;
            awaddr_q <= 0; wdata_q <= 0; wstrb_q <= 0; rdata_q <= 0; rresp_q <= 0; bresp_q <= 0;
            mtime_q <= 0; mtimecmp_q <= '1; tick_q <= 0;
        end else begin
            tick_q <= tick ? 0 : tick_q + 1;
            if (tick) mtime_q <= mtime_q + 64'd1;
            if (s_rvalid && s_rready) rvalid_q <= 0;
            if (s_bvalid && s_bready) bvalid_q <= 0;
            if (s_arvalid && s_arready) begin
                rvalid_q <= 1; rresp_q <= 2'b00;
                case (roff)
                    16'h0000: rdata_q <= {31'b0, msip_q};
                    16'h4000: rdata_q <= mtimecmp_q[31:0];
                    16'h4004: rdata_q <= mtimecmp_q[63:32];
                    16'hbff8: rdata_q <= mtime_q[31:0];
                    16'hbffc: rdata_q <= mtime_q[63:32];
                    default:  rdata_q <= 0;
                endcase
                if (s_araddr[1:0] != 0) begin rdata_q <= 0; rresp_q <= 2'b10; end
            end
            if (s_awvalid && s_awready) begin aw_have_q <= 1; awaddr_q <= s_awaddr; end
            if (s_wvalid && s_wready) begin w_have_q <= 1; wdata_q <= s_wdata; wstrb_q <= s_wstrb; end
            if (do_write) begin
                aw_have_q <= 0; w_have_q <= 0; bvalid_q <= 1;
                bresp_q <= write_ok ? 2'b00 : 2'b10;
                if (write_ok) case (woff)
                    16'h0000: msip_q <= wd[0];
                    16'h4000: mtimecmp_q[31:0] <= wd;
                    16'h4004: mtimecmp_q[63:32] <= wd;
                    16'hbff8: mtime_q[31:0] <= wd;   // a software write wins over this cycle's tick
                    16'hbffc: mtime_q[63:32] <= wd;
                    default: begin end
                endcase
            end
        end
    end
endmodule
