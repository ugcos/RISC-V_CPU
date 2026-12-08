`timescale 1ns/1ps
// V5 wide DMA: 256-bit AXI4 master straight onto HMIC_S (no 32-bit bridge).
// Addresses are byte offsets inside the DDR window, 32-byte aligned; lengths
// are in 32-byte lines. Independent read and write engines, each with up to
// cfg_out bursts outstanding (ID 0, in order). Bursts never cross a 4 KiB
// DDR row (HMIC column-address rounding, UG042003 2.8.2) and are at most
// cfg_burst beats (1..MAX_BURST).
// Read: an AR is issued only when the read FIFO has room for every beat
// already requested plus this burst, so RREADY is constant 1 (HMIC rule).
// Write: an AW is issued only when its whole burst is already in the write
// FIFO, so W beats are back to back and the bus is never held waiting.
module v5_wdma #(
    parameter MAX_BURST=16, parameter MAX_OUT=4,
    parameter RD_AW=6, parameter WR_AW=5, parameter LEN_W=24
) (
    input wire clk, input wire rst_n,
    input wire [8:0] cfg_burst,
    input wire [3:0] cfg_out,
    input wire clear_err,
    output reg rd_err, output reg wr_err,
    // read command / stream
    input wire rd_cmd_valid, output wire rd_cmd_ready,
    input wire [31:0] rd_cmd_addr, input wire [LEN_W-1:0] rd_cmd_lines,
    output wire rd_valid, output wire [255:0] rd_data, input wire rd_ready,
    output wire rd_idle,
    // write command / stream
    input wire wr_cmd_valid, output wire wr_cmd_ready,
    input wire [31:0] wr_cmd_addr, input wire [LEN_W-1:0] wr_cmd_lines,
    input wire wr_valid, output wire wr_ready,
    input wire [255:0] wr_data, input wire [31:0] wr_strb,
    output wire wr_idle,
    // statistics
    output reg [31:0] stat_ar, output reg [31:0] stat_aw,
    output reg [15:0] stat_rlat_min, output reg [15:0] stat_rlat_max,
    input wire stat_clear,
    // AXI4 256-bit master
    output reg [31:0] m_axi_araddr, output reg [7:0] m_axi_arlen,
    output wire [2:0] m_axi_arsize, output wire [1:0] m_axi_arburst,
    output reg m_axi_arvalid, input wire m_axi_arready,
    input wire [255:0] m_axi_rdata, input wire [1:0] m_axi_rresp,
    input wire m_axi_rlast, input wire m_axi_rvalid, output wire m_axi_rready,
    output reg [31:0] m_axi_awaddr, output reg [7:0] m_axi_awlen,
    output wire [2:0] m_axi_awsize, output wire [1:0] m_axi_awburst,
    output reg m_axi_awvalid, input wire m_axi_awready,
    output wire [255:0] m_axi_wdata, output wire [31:0] m_axi_wstrb,
    output wire m_axi_wlast, output wire m_axi_wvalid, input wire m_axi_wready,
    input wire [1:0] m_axi_bresp, input wire m_axi_bvalid, output wire m_axi_bready
);
    localparam RD_DEPTH=1<<RD_AW, WR_DEPTH=1<<WR_AW;
    assign m_axi_arsize=3'd5, m_axi_arburst=2'b01;
    assign m_axi_awsize=3'd5, m_axi_awburst=2'b01;
    assign m_axi_rready=1'b1, m_axi_bready=1'b1;

    function [8:0] plan;
        input [31:0] addr; input [LEN_W-1:0] left; input [8:0] burst;
        reg [8:0] row; reg [8:0] b;
        begin
            row=9'd128-{2'd0,addr[11:5]};
            b=(burst==0)?9'd1:((burst>MAX_BURST)?MAX_BURST[8:0]:burst);
            if(row<b) b=row;
            if(left<b) b=left[8:0];
            plan=b;
        end
    endfunction
    wire [3:0] out_lim=(cfg_out==0)?4'd1:((cfg_out>MAX_OUT)?MAX_OUT[3:0]:cfg_out);

    // ---------------- read engine ----------------
    reg r_act; reg [31:0] r_addr; reg [LEN_W-1:0] r_left;
    reg [3:0] r_out;                  // bursts outstanding
    reg [RD_AW:0] r_resv;             // beats requested, not yet received
    wire [RD_AW:0] r_cnt;
    wire r_push=m_axi_rvalid;
    wire [8:0] r_beats=plan(r_addr,r_left,cfg_burst);
    wire r_room=({1'b0,r_cnt}+{1'b0,r_resv}+{1'b0,r_beats})<=RD_DEPTH;
    wire ar_fire=m_axi_arvalid&&m_axi_arready;
    wire r_last=m_axi_rvalid&&m_axi_rlast;
    assign rd_cmd_ready=!r_act;
    assign rd_idle=!r_act&&(r_out==0)&&!m_axi_arvalid;
    reg [15:0] r_lat; reg r_lat_on;
    v5_fifo #(.W(256),.AW(RD_AW)) rfifo(.clk(clk),.rst_n(rst_n),
        .push(r_push),.din(m_axi_rdata),.full(),
        .valid(rd_valid),.dout(rd_data),.pop(rd_ready),.count(r_cnt));
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            r_act<=0; r_addr<=0; r_left<=0; r_out<=0; r_resv<=0;
            m_axi_arvalid<=0; m_axi_araddr<=0; m_axi_arlen<=0; rd_err<=0;
            stat_ar<=0; r_lat<=0; r_lat_on<=0; stat_rlat_min<=16'hffff; stat_rlat_max<=0;
        end else begin
            if(clear_err) rd_err<=0;
            if(rd_cmd_valid&&!r_act&&rd_cmd_lines!=0) begin
                r_act<=1; r_addr<=rd_cmd_addr; r_left<=rd_cmd_lines;
            end
            if(!m_axi_arvalid&&r_act&&r_out<out_lim&&r_room) begin
                m_axi_arvalid<=1; m_axi_araddr<=r_addr; m_axi_arlen<=r_beats-1'b1;
                r_addr<=r_addr+{r_beats,5'd0};
                r_left<=r_left-r_beats;
                if(r_left==r_beats) r_act<=0;
            end else if(ar_fire) m_axi_arvalid<=0;
            r_out<=r_out+(ar_fire?1'b1:1'b0)-(r_last?1'b1:1'b0);
            r_resv<=r_resv+(ar_fire?{1'b0,m_axi_arlen}+1'b1:0)-(r_push?1'b1:1'b0);
            if(m_axi_rvalid&&m_axi_rresp!=0) rd_err<=1;
            // latency AR handshake -> first R beat, measured when one burst at a time
            if(stat_clear) begin stat_ar<=0; stat_rlat_min<=16'hffff; stat_rlat_max<=0; r_lat_on<=0; end
            else begin
                if(ar_fire) stat_ar<=stat_ar+1'b1;
                if(ar_fire&&r_out==0&&!r_lat_on) begin r_lat_on<=1; r_lat<=0; end
                else if(r_lat_on) begin
                    if(m_axi_rvalid) begin
                        r_lat_on<=0;
                        if(r_lat<stat_rlat_min) stat_rlat_min<=r_lat;
                        if(r_lat>stat_rlat_max) stat_rlat_max<=r_lat;
                    end else if(r_lat!=16'hffff) r_lat<=r_lat+1'b1;
                end
            end
        end
    end

    // ---------------- write engine ----------------
    reg w_act; reg [31:0] w_addr; reg [LEN_W-1:0] w_left;
    reg [3:0] w_out;                  // AW issued, B not yet received
    reg [WR_AW:0] w_commit;           // FIFO lines owned by issued AWs, not yet sent
    wire [WR_AW:0] w_cnt;
    wire w_fvalid; wire [287:0] w_fdout;
    wire w_full;
    assign wr_ready=!w_full;
    wire [8:0] w_beats=plan(w_addr,w_left,cfg_burst);
    wire [9:0] w_free_lines={{(9-WR_AW){1'b0}},w_cnt}-{{(9-WR_AW){1'b0}},w_commit};
    wire w_have=(w_free_lines>={1'b0,w_beats});
    wire aw_fire=m_axi_awvalid&&m_axi_awready;
    // queue of issued burst lengths for the W channel (in AW order)
    reg [7:0] q_len [0:7];
    reg [2:0] q_wp, q_rp; reg [3:0] q_n;
    reg [7:0] w_idx;
    wire w_go=(q_n!=0)&&w_fvalid;
    wire w_fire=w_go&&m_axi_wready;
    wire w_lastbeat=(w_idx==q_len[q_rp]);
    assign m_axi_wvalid=w_go;
    assign m_axi_wdata=w_fdout[255:0];
    assign m_axi_wstrb=w_fdout[287:256];
    assign m_axi_wlast=w_lastbeat;
    assign wr_cmd_ready=!w_act;
    assign wr_idle=!w_act&&(w_out==0)&&!m_axi_awvalid&&(q_n==0);
    v5_fifo #(.W(288),.AW(WR_AW)) wfifo(.clk(clk),.rst_n(rst_n),
        .push(wr_valid),.din({wr_strb,wr_data}),.full(w_full),
        .valid(w_fvalid),.dout(w_fdout),.pop(w_fire),.count(w_cnt));
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            w_act<=0; w_addr<=0; w_left<=0; w_out<=0; w_commit<=0;
            m_axi_awvalid<=0; m_axi_awaddr<=0; m_axi_awlen<=0; wr_err<=0;
            q_wp<=0; q_rp<=0; q_n<=0; w_idx<=0; stat_aw<=0;
        end else begin
            if(clear_err) wr_err<=0;
            if(wr_cmd_valid&&!w_act&&wr_cmd_lines!=0) begin
                w_act<=1; w_addr<=wr_cmd_addr; w_left<=wr_cmd_lines;
            end
            if(!m_axi_awvalid&&w_act&&w_out<out_lim&&q_n<8&&w_have) begin
                m_axi_awvalid<=1; m_axi_awaddr<=w_addr; m_axi_awlen<=w_beats-1'b1;
                w_addr<=w_addr+{w_beats,5'd0};
                w_left<=w_left-w_beats;
                if(w_left==w_beats) w_act<=0;
            end else if(aw_fire) m_axi_awvalid<=0;
            // commit lines when the AW is planned (prevents double counting)
            w_commit<=w_commit
                +((!m_axi_awvalid&&w_act&&w_out<out_lim&&q_n<8&&w_have)?w_beats[WR_AW:0]:0)
                -(w_fire?1'b1:1'b0);
            if(aw_fire) begin q_len[q_wp]<=m_axi_awlen; q_wp<=q_wp+1'b1; end
            q_n<=q_n+(aw_fire?1'b1:1'b0)-((w_fire&&w_lastbeat)?1'b1:1'b0);
            if(w_fire) begin
                if(w_lastbeat) begin w_idx<=0; q_rp<=q_rp+1'b1; end
                else w_idx<=w_idx+1'b1;
            end
            w_out<=w_out+(aw_fire?1'b1:1'b0)-(m_axi_bvalid?1'b1:1'b0);
            if(m_axi_bvalid&&m_axi_bresp!=0) wr_err<=1;
            if(stat_clear) stat_aw<=0; else if(aw_fire) stat_aw<=stat_aw+1'b1;
        end
    end
endmodule
