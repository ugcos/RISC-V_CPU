// AXI-B1 AXI4-Lite slave -> native slave request (ICD section 4). Used in front of bench_io and of
// the unmodified v5_soc_bridge, so those see exactly the T081 md_* address/mask/data fields.
// One transaction at a time; read wins when AR and AW/W arrive together. While the CPU domain is in
// reset the native response is drained (ready=1) so a response left over from before reset is dropped.
module soc_axil_native (
    input wire clk_i, rst_i,
    input wire [31:0] s_awaddr, input wire s_awvalid, output wire s_awready,
    input wire [31:0] s_wdata, input wire [3:0] s_wstrb, input wire s_wvalid, output wire s_wready,
    output wire [1:0] s_bresp, output wire s_bvalid, input wire s_bready,
    input wire [31:0] s_araddr, input wire s_arvalid, output wire s_arready,
    output wire [31:0] s_rdata, output wire [1:0] s_rresp, output wire s_rvalid, input wire s_rready,
    output wire n_valid_o, input wire n_ready_i,
    output wire [31:0] n_addr_o, n_data_o, output wire n_write_o, output wire [3:0] n_mask_o,
    output wire [2:0] n_owner_o,
    input wire n_valid_i, output wire n_ready_o,
    input wire [31:0] n_data_i, input wire n_error_i
);
    typedef enum logic [2:0] {Idle, Request, Wait, RResp, BResp} state_t;
    state_t state_q;
    logic aw_have_q, w_have_q, write_q, err_q;
    logic [31:0] addr_q, wdata_q, rdata_q;
    logic [3:0] wstrb_q;
    assign s_arready = !rst_i && state_q == Idle && !aw_have_q && !w_have_q;
    assign s_awready = !rst_i && state_q == Idle && !aw_have_q && !s_arvalid;
    assign s_wready = !rst_i && state_q == Idle && !w_have_q && !s_arvalid;
    assign s_rvalid = !rst_i && state_q == RResp;
    assign s_rdata = rdata_q;
    assign s_rresp = err_q ? 2'b10 : 2'b00;
    assign s_bvalid = !rst_i && state_q == BResp;
    assign s_bresp = err_q ? 2'b10 : 2'b00;
    assign n_valid_o = !rst_i && state_q == Request;
    assign n_addr_o = addr_q;
    assign n_data_o = wdata_q;
    assign n_write_o = write_q;
    assign n_mask_o = write_q ? wstrb_q : 4'b0000;
    assign n_owner_o = 3'b000;
    assign n_ready_o = rst_i || state_q == Wait;
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            state_q <= Idle; aw_have_q <= 0; w_have_q <= 0; write_q <= 0; err_q <= 0;
            addr_q <= 0; wdata_q <= 0; rdata_q <= 0; wstrb_q <= 0;
        end else case (state_q)
            Idle: begin
                if (s_arvalid && s_arready) begin
                    addr_q <= s_araddr; write_q <= 0; state_q <= Request;
                end else begin
                    if (s_awvalid && s_awready) begin addr_q <= s_awaddr; aw_have_q <= 1; end
                    if (s_wvalid && s_wready) begin wdata_q <= s_wdata; wstrb_q <= s_wstrb; w_have_q <= 1; end
                    if ((aw_have_q || (s_awvalid && s_awready)) && (w_have_q || (s_wvalid && s_wready))) begin
                        write_q <= 1; state_q <= Request;
                    end
                end
            end
            Request: if (n_ready_i) state_q <= Wait;
            Wait: if (n_valid_i) begin
                rdata_q <= write_q ? 32'b0 : n_data_i; err_q <= n_error_i;
                aw_have_q <= 0; w_have_q <= 0;
                state_q <= write_q ? BResp : RResp;
            end
            RResp: if (s_rready) state_q <= Idle;
            BResp: if (s_bready) state_q <= Idle;
            default: state_q <= Idle;
        endcase
    end
`ifndef SYNTHESIS
    always @(posedge clk_i) if (!rst_i && n_valid_i && state_q != Wait) $fatal(1, "AXIL_NATIVE_UNSOLICITED");
`endif
endmodule
