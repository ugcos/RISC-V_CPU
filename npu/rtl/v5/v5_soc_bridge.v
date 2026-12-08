`timescale 1ns/1ps
// V5 SoC register bridge: CPU data-port MMIO slave (clk_c, 100 MHz) -> NPU register bus (clk_n, 93.75 MHz).
// CPU side speaks the T079 core's d_req/d_rsp valid/ready protocol (one request at a time, owner echoed).
// Crossing: four-phase request/acknowledge, each level through a two-flop synchronizer.
//   CPU: accept -> hold {we,addr,wdata} -> req=1 ; ack seen -> capture rdata, req=0, respond ; ack low -> idle
//   NPU: req seen && !ack -> n_req until n_done (one two-cycle register access: n_gnt strobe, then n_done
//        with read data) -> hold rdata, ack=1 ; req low -> ack=0
// Hold registers are written only while the opposite side is not sampling them (req=0 / ack=0), so the
// multi-bit data never changes while it is being read in the other domain.
// Window: WIN_BASE..WIN_LIMIT -> NPU reg address (addr - WIN_BASE)[15:0]. Word-aligned addresses only;
// stores must be full-word (mask F), loads arrive with mask 0 and return the word; writes only to the NPU control registers and the CPU mailbox (others answer with error=1).
// busy: high from accept until the response is taken (the SoC top stalls other data requests meanwhile,
// so responses never overlap on the shared response channel).
// WR_EXT=1 (Linux+NPU SoC, docs/soc/linux_npu_eth_plan.md 2.3) also accepts writes to CLEAR 0x084 and OWNER 0x1C0.
module v5_soc_bridge #(parameter [31:0] WIN_BASE=32'h40002000, parameter [31:0] WIN_LIMIT=32'h4000B000,
    parameter WR_EXT=0) (
    input wire clk_c, input wire rst_c,
    input wire req_valid, output wire req_ready,
    input wire [31:0] req_addr, input wire [31:0] req_data, input wire req_write,
    input wire [3:0] req_mask, input wire [2:0] req_owner,
    output reg rsp_valid, input wire rsp_ready, output reg [31:0] rsp_data, output reg rsp_error,
    output reg [2:0] rsp_owner, output wire busy,
    input wire clk_n, input wire rst_n_n,
    output wire n_req, output wire n_we, output wire [15:0] n_addr, output wire [31:0] n_wdata,
    input wire n_gnt, input wire n_done, input wire [31:0] n_rdata
);
    // ---------------- CPU domain ----------------
    localparam C_IDLE=2'd0, C_WAIT=2'd1, C_RSP=2'd2;
    reg [1:0] cst;
    reg c_req;
    reg h_we; reg [15:0] h_addr; reg [31:0] h_wdata;          // held for the NPU domain
    (* syn_preserve=1 *) reg [1:0] ack_sync;
    wire ack_c=ack_sync[1];
    reg [31:0] n_hold;                                          // NPU domain, held for the CPU domain
    reg n_ack;                                                  // NPU domain acknowledge level
    wire [31:0] off=req_addr-WIN_BASE;
    wire wr_ok=(off[15:0]==16'h0100)||(off[15:0]==16'h0104)||(off[15:0]==16'h0108)||(off[15:0]==16'h010C)||
               (off[15:0]==16'h0120)||(off[15:0]==16'h0124)||
               (WR_EXT!=0&&((off[15:0]==16'h0084)||(off[15:0]==16'h01C0)));
    // T079 loads carry mask 0 (size is not forwarded past the cache); stores carry their byte mask
    wire bad=(req_write&&req_mask!=4'hF)||(req_addr[1:0]!=2'b00)||(req_addr<WIN_BASE)||(req_addr>=WIN_LIMIT)||(req_write&&!wr_ok);
    assign req_ready=(cst==C_IDLE)&&!ack_c&&!rsp_valid;
    assign busy=(cst!=C_IDLE)||rsp_valid;
    always @(posedge clk_c) begin
        if(rst_c) ack_sync<=2'b00; else ack_sync<={ack_sync[0],n_ack};
    end
    always @(posedge clk_c) begin
        if(rst_c) begin
            cst<=C_IDLE; c_req<=0; rsp_valid<=0; rsp_data<=0; rsp_error<=0; rsp_owner<=0;
            h_we<=0; h_addr<=0; h_wdata<=0;
        end else case(cst)
            C_IDLE: if(req_valid&&req_ready) begin
                rsp_owner<=req_owner;
                if(bad) begin rsp_valid<=1; rsp_error<=1; rsp_data<=0; cst<=C_RSP; end
                else begin h_we<=req_write; h_addr<=off[15:0]; h_wdata<=req_data; c_req<=1; cst<=C_WAIT; end
            end
            C_WAIT: if(ack_c) begin
`ifdef MUT_BR_NOHOLD
                rsp_data<=n_rdata;                              // mutation: sample the live NPU read mux
`else
                rsp_data<=n_hold;
`endif
                rsp_error<=0; rsp_valid<=1; c_req<=0; cst<=C_RSP;
            end
            default: if(rsp_ready) begin rsp_valid<=0; cst<=C_IDLE; end
        endcase
    end
    // ---------------- NPU domain ----------------
    (* syn_preserve=1 *) reg [1:0] req_sync;
    wire req_n=req_sync[1];
`ifdef MUT_BR_NOACK
    assign n_req=req_n;                                         // mutation: repeat the access until req drops
`else
    assign n_req=req_n&&!n_ack;
`endif
    assign n_we=h_we, n_addr=h_addr, n_wdata=h_wdata;
    always @(posedge clk_n or negedge rst_n_n) begin
        if(!rst_n_n) begin req_sync<=2'b00; n_ack<=0; n_hold<=0; end
        else begin
            req_sync<={req_sync[0],c_req};
            if(n_req&&n_done) begin n_hold<=n_rdata; n_ack<=1; end
            else if(!req_n) n_ack<=0;
        end
    end
endmodule
