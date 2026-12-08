`timescale 1ns/1ps
// Byte-stream / AXI4 DMA, 32-bit data, one outstanding INCR burst.
// A hard reset is legal only when the attached AXI fabric is reset with it.
// abort is a soft cancellation: issued AXI requests remain valid and drain.
module axi_dma #(
    parameter MAX_BURST = 16 // legal range: 1 .. 256 AXI beats
) (
    input wire clk,
    input wire rst_n,
    input wire cmd_valid,
    output wire cmd_ready,
    input wire cmd_write,
    input wire [31:0] cmd_addr,
    input wire [31:0] cmd_bytes,
    input wire abort,
    output wire busy,
    output reg done,
    output reg [3:0] error,
    output wire m_valid,
    input wire m_ready,
    output wire [7:0] m_data,
    output wire m_last,
    input wire s_valid,
    output wire s_ready,
    input wire [7:0] s_data,
    input wire s_last,
    output wire [31:0] m_axi_araddr,
    output wire [7:0] m_axi_arlen,
    output wire [2:0] m_axi_arsize,
    output wire [1:0] m_axi_arburst,
    output wire m_axi_arvalid,
    input wire m_axi_arready,
    input wire [31:0] m_axi_rdata,
    input wire [1:0] m_axi_rresp,
    input wire m_axi_rlast,
    input wire m_axi_rvalid,
    output wire m_axi_rready,
    output wire [31:0] m_axi_awaddr,
    output wire [7:0] m_axi_awlen,
    output wire [2:0] m_axi_awsize,
    output wire [1:0] m_axi_awburst,
    output wire m_axi_awvalid,
    input wire m_axi_awready,
    output wire [31:0] m_axi_wdata,
    output wire [3:0] m_axi_wstrb,
    output wire m_axi_wlast,
    output wire m_axi_wvalid,
    input wire m_axi_wready,
    input wire [1:0] m_axi_bresp,
    input wire m_axi_bvalid,
    output wire m_axi_bready
);
    localparam [3:0] ST_IDLE=0, ST_PLAN=1, ST_RADDR=2,
                     ST_RDATA=3, ST_EMIT=4, ST_WADDR=5,
                     ST_PACK=6, ST_WDATA=7, ST_BRESP=8,
                     ST_DONE=9;
    reg [3:0] state;
    reg direction;
    reg cancelled;
    reg [31:0] next_addr, bytes_left, burst_addr;
    reg [8:0] burst_beats, beat_index;
    reg [1:0] first_lane, lane;
    reg [2:0] emit_left;
    reg [31:0] read_word, write_word;
    reg [3:0] write_mask;
    reg read_word_last;
    wire [32:0] command_end = {1'b0,cmd_addr}+{1'b0,cmd_bytes};
    wire cancelling = cancelled || abort || (error!=0);
    wire expected_rlast = (beat_index==burst_beats-1'b1);
    wire rlast_bad = (m_axi_rlast!=expected_rlast);
    wire [2:0] read_capacity = (beat_index==0) ?
                                    (3'd4-{1'b0,first_lane}) : 3'd4;

    // Aligned physical beats cover the requested byte interval. The leading
    // and trailing bytes outside that interval are discarded/masked locally.
    function [8:0] planned_beats;
        input [31:0] address;
        input [31:0] remaining;
        reg [32:0] needed;
        reg [10:0] to_boundary;
        begin
            needed=({1'b0,remaining}+{31'd0,address[1:0]}+33'd3)>>2;
            to_boundary=11'd1024-{1'b0,address[11:2]};
            if(needed>MAX_BURST) needed=MAX_BURST;
            if(needed>to_boundary) needed=to_boundary;
            planned_beats=needed[8:0];
        end
    endfunction

    assign cmd_ready=(state==ST_IDLE) && !abort;
    assign busy=(state!=ST_IDLE);
    // A soft cancellation is explicitly allowed to discard pending stream
    // output; it never retracts an AXI VALID. No stream bytes follow abort.
    assign m_valid=(state==ST_EMIT) && !cancelling;
    assign m_data=read_word[lane*8+:8];
    assign m_last=m_valid && (bytes_left==1);
    assign s_ready=(state==ST_PACK) && !cancelling;
    assign m_axi_araddr=burst_addr;
    assign m_axi_arlen=burst_beats-1'b1;
    assign m_axi_arsize=3'd2;
    assign m_axi_arburst=2'b01;
    assign m_axi_arvalid=(state==ST_RADDR);
    assign m_axi_rready=(state==ST_RDATA);
    assign m_axi_awaddr=burst_addr;
    assign m_axi_awlen=burst_beats-1'b1;
    assign m_axi_awsize=3'd2;
    assign m_axi_awburst=2'b01;
    assign m_axi_awvalid=(state==ST_WADDR);
    assign m_axi_wdata=write_word;
    assign m_axi_wstrb=write_mask;
    assign m_axi_wlast=(beat_index==burst_beats-1'b1);
    assign m_axi_wvalid=(state==ST_WDATA);
    assign m_axi_bready=(state==ST_BRESP);

    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            state<=ST_IDLE; direction<=0; cancelled<=0;
            done<=0; error<=0;
            next_addr<=0; bytes_left<=0; burst_addr<=0;
            burst_beats<=0; beat_index<=0; first_lane<=0; lane<=0;
            emit_left<=0; read_word<=0; write_word<=0; write_mask<=0;
            read_word_last<=0;
        end else begin
            done<=0;
            if((state!=ST_IDLE) && (state!=ST_DONE) && abort) begin
                cancelled<=1;
                if(error==0) error<=4'd4;
            end
            case(state)
                ST_IDLE: if(cmd_valid && cmd_ready) begin
                    direction<=cmd_write;
                    next_addr<=cmd_addr;
                    bytes_left<=cmd_bytes;
                    cancelled<=0;
                    error<=0;
                    if((cmd_bytes==0) || (command_end>33'h100000000)) begin
                        error<=4'd1;
                        state<=ST_DONE;
                    end else state<=ST_PLAN;
                end
                ST_PLAN: begin
                    if(cancelling) state<=ST_DONE;
                    else begin
                        burst_addr<={next_addr[31:2],2'b00};
                        burst_beats<=planned_beats(next_addr,bytes_left);
                        first_lane<=next_addr[1:0];
                        beat_index<=0;
                        state<=direction ? ST_WADDR : ST_RADDR;
                    end
                end
                // Once VALID is exposed it stays asserted through abort until
                // READY accepts it. W data intentionally follows the AW ack;
                // this is legal with fully independent AXI AW/W channels.
                ST_RADDR: if(m_axi_arready) state<=ST_RDATA;
                ST_RDATA: if(m_axi_rvalid) begin
                    if(rlast_bad && (error==0) && !abort) error<=4'd3;
                    else if((m_axi_rresp!=0) && (error==0) && !abort)
                        error<=4'd2;
                    if(cancelling || (m_axi_rresp!=0) || rlast_bad) begin
                        // Observe actual RLAST even if the slave sends it late.
                        // A slave which never ends the burst must be recovered
                        // by fabric reset; no timeout drops live AXI state.
                        if(m_axi_rlast) state<=ST_DONE;
                        else if(beat_index!=9'h1ff) beat_index<=beat_index+1'b1;
                    end else begin
                        read_word<=m_axi_rdata;
                        read_word_last<=m_axi_rlast;
                        lane<=(beat_index==0) ? first_lane : 2'd0;
                        emit_left<=(bytes_left<read_capacity) ?
                                                    bytes_left[2:0] : read_capacity;
                        state<=ST_EMIT;
                    end
                end
                ST_EMIT: begin
                    if(cancelling) begin
                        if(read_word_last) state<=ST_DONE;
                        else begin
                            beat_index<=beat_index+1'b1;
                            state<=ST_RDATA;
                        end
                    end else if(m_ready) begin
                        bytes_left<=bytes_left-1'b1;
                        next_addr<=next_addr+1'b1;
                        lane<=lane+1'b1;
                        emit_left<=emit_left-1'b1;
                        if(emit_left==1) begin
                            if(read_word_last)
                                state<=(bytes_left==1) ? ST_DONE : ST_PLAN;
                            else begin
                                beat_index<=beat_index+1'b1;
                                state<=ST_RDATA;
                            end
                        end
                    end
                end
                ST_WADDR: if(m_axi_awready) begin
                    write_word<=0; write_mask<=0; lane<=first_lane;
                    state<=ST_PACK;
                end
                ST_PACK: begin
                    if(cancelling) begin
                        // An acknowledged AW promises the complete burst.
                        // Remaining beats are sent with no byte strobes.
                        write_word<=0; write_mask<=0;
                        state<=ST_WDATA;
                    end else if(s_valid) begin
                        bytes_left<=bytes_left-1'b1;
                        next_addr<=next_addr+1'b1;
                        write_word[lane*8+:8]<=s_data;
                        write_mask[lane]<=1;
                        lane<=lane+1'b1;
                        if(s_last!=(bytes_left==1)) begin
                            error<=4'd3;
                            write_word<=0; write_mask<=0;
                            state<=ST_WDATA;
                        end else if((lane==3) || (bytes_left==1))
                            state<=ST_WDATA;
                    end
                end
                ST_WDATA: if(m_axi_wready) begin
                    if(m_axi_wlast) state<=ST_BRESP;
                    else begin
                        beat_index<=beat_index+1'b1;
                        lane<=0; write_word<=0; write_mask<=0;
                        state<=ST_PACK;
                    end
                end
                ST_BRESP: if(m_axi_bvalid) begin
                    if((m_axi_bresp!=0) && (error==0) && !abort)
                        error<=4'd2;
                    if(cancelling || (m_axi_bresp!=0) || (bytes_left==0))
                        state<=ST_DONE;
                    else state<=ST_PLAN;
                end
                ST_DONE: begin done<=1; state<=ST_IDLE; end
                default: begin error<=4'd3; state<=ST_DONE; end
            endcase
        end
    end
endmodule
