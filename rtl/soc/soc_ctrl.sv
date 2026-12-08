// AXI-B1 SoC control block (ICD section 6): ID, NPU-done interrupt pending (W1C) / enable, status.
// irq_o = |(pending & enable) drives the CPU machine external interrupt. A set event wins over a
// clear in the same cycle, so a completion is never lost. Writes need WSTRB=F and a word address.
// DebugPort (Linux MMU trace, rtl/linux/linux_trace.sv): offsets 0x40-0x80 are passed to dbg_*, and status bit 2
// reads 1. With DebugPort = 0 those offsets answer SLVERR exactly as before and dbg_we_o stays 0.
module soc_ctrl #(parameter logic [31:0] DdrBase = 32'hc0000000, DdrBytes = 32'h40000000,
                  parameter bit DebugPort = 0) (
    input wire clk_i, rst_i,
    input wire [31:0] s_awaddr, input wire s_awvalid, output wire s_awready,
    input wire [31:0] s_wdata, input wire [3:0] s_wstrb, input wire s_wvalid, output wire s_wready,
    output wire [1:0] s_bresp, output wire s_bvalid, input wire s_bready,
    input wire [31:0] s_araddr, input wire s_arvalid, output wire s_arready,
    output wire [31:0] s_rdata, output wire [1:0] s_rresp, output wire s_rvalid, input wire s_rready,
    input wire npu_done_i,   // one-cycle pulse, CPU clock domain
    input wire ddr_ready_i,  // synchronised level
    output wire irq_o,
    output wire dbg_we_o, output wire [7:0] dbg_waddr_o, dbg_raddr_o, output wire [31:0] dbg_wdata_o,
    input wire [31:0] dbg_rdata_i
);
    logic aw_have_q, w_have_q, rvalid_q, bvalid_q, pending_q, enable_q;
    logic [31:0] awaddr_q, wdata_q, rdata_q;
    logic [3:0] wstrb_q;
    logic [1:0] rresp_q, bresp_q;
    assign irq_o = pending_q && enable_q;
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
    wire dbg_w = DebugPort && wa[7:0] >= 8'h40 && wa[7:0] <= 8'h80;
    wire dbg_r = DebugPort && s_araddr[7:0] >= 8'h40 && s_araddr[7:0] <= 8'h80;
    wire write_ok = ws == 4'hf && wa[1:0] == 0 && (wa[7:0] == 8'h04 || wa[7:0] == 8'h08 || dbg_w);
    assign dbg_we_o = do_write && write_ok && dbg_w;
    assign dbg_waddr_o = wa[7:0];
    assign dbg_wdata_o = wd;
    assign dbg_raddr_o = s_araddr[7:0];
    wire clear = do_write && write_ok && wa[7:0] == 8'h04 && wd[0];
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            aw_have_q <= 0; w_have_q <= 0; rvalid_q <= 0; bvalid_q <= 0; pending_q <= 0; enable_q <= 0;
            awaddr_q <= 0; wdata_q <= 0; wstrb_q <= 0; rdata_q <= 0; rresp_q <= 0; bresp_q <= 0;
        end else begin
            if (npu_done_i) pending_q <= 1;
            else if (clear) pending_q <= 0;
            if (s_rvalid && s_rready) rvalid_q <= 0;
            if (s_bvalid && s_bready) bvalid_q <= 0;
            if (s_arvalid && s_arready) begin
                rvalid_q <= 1; rresp_q <= 2'b00;
                case (s_araddr[7:0])
                    8'h00: rdata_q <= 32'h534f4231;
                    8'h04: rdata_q <= {31'b0, pending_q};
                    8'h08: rdata_q <= {31'b0, enable_q};
                    8'h0c: rdata_q <= {29'b0, DebugPort, irq_o, ddr_ready_i};
                    8'h10: rdata_q <= DdrBase;
                    8'h14: rdata_q <= DdrBytes;
                    default: if (dbg_r) rdata_q <= dbg_rdata_i; else begin rdata_q <= 0; rresp_q <= 2'b10; end
                endcase
                if (s_araddr[1:0] != 0) begin rdata_q <= 0; rresp_q <= 2'b10; end
            end
            if (s_awvalid && s_awready) begin aw_have_q <= 1; awaddr_q <= s_awaddr; end
            if (s_wvalid && s_wready) begin w_have_q <= 1; wdata_q <= s_wdata; wstrb_q <= s_wstrb; end
            if (do_write) begin
                aw_have_q <= 0; w_have_q <= 0; bvalid_q <= 1;
                bresp_q <= write_ok ? 2'b00 : 2'b10;
                if (write_ok && wa[7:0] == 8'h08) enable_q <= wd[0];
            end
        end
    end
endmodule
