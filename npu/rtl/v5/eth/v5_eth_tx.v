`timescale 1ns/1ps
// Ethernet II / IPv4 / UDP transmit (125 MHz GMII bytes to v5_rgmii_io).
// One frame per entry of the length FIFO (payload length L, written when the payload is committed).
// After a length L appears the transmitter waits until all L payload bytes are visible in the data FIFO
// (d_level >= L; a frame must never stall once started), then sends: 7x55 D5, peer MAC, LOCAL_MAC, 0800,
// IPv4 header (no options, DF, TTL 64, checksum), UDP header (checksum 0), L payload bytes, zero pad
// to the 60-byte minimum, FCS, then 12 idle cycles. Frames are only sent once a peer is known.
module v5_eth_tx #(parameter [47:0] LOCAL_MAC=48'h02_00_00_56_35_01, parameter [31:0] LOCAL_IP=32'hC0A8010B,
                   parameter [15:0] LOCAL_PORT=16'd5005) (
    input wire clk, input wire rst_n,
    input wire len_valid, input wire [15:0] len_data, output reg len_re,
    input wire d_valid, input wire [7:0] d_data, output wire d_re, input wire [11:0] d_level,
    input wire [47:0] peer_mac, input wire [31:0] peer_ip, input wire [15:0] peer_port, input wire peer_valid,
    output reg tx_en, output reg [7:0] txd, output reg [15:0] n_sent, output reg underrun
);
    function [31:0] crc8; input [31:0] c; input [7:0] d; integer i; reg [31:0] x; begin
        x=c^{24'd0,d}; for(i=0;i<8;i=i+1) x=x[0]?((x>>1)^32'hEDB88320):(x>>1); crc8=x; end endfunction
    localparam S_IDLE=3'd0, S_WAIT=3'd1, S_PRE=3'd2, S_HDR=3'd3, S_PAY=3'd4, S_PAD=3'd5, S_FCS=3'd6, S_IFG=3'd7;
    reg [2:0] st; reg [10:0] k; reg [15:0] L; reg [31:0] crc; reg [15:0] csum;
    wire [15:0] iplen=L+16'd28, udplen=L+16'd8;
    // IPv4 header checksum over the 10 header words (checksum field = 0)
    wire [19:0] s0=20'h04500+iplen+20'h04000+20'h04011+LOCAL_IP[31:16]+LOCAL_IP[15:0]+peer_ip[31:16]+peer_ip[15:0];
    wire [16:0] s1=s0[15:0]+s0[19:16];
    wire [15:0] s2=s1[15:0]+s1[16];
    reg [7:0] hb;
    always @* begin
        case(k)
            0: hb=peer_mac[47:40]; 1: hb=peer_mac[39:32]; 2: hb=peer_mac[31:24]; 3: hb=peer_mac[23:16];
            4: hb=peer_mac[15:8];  5: hb=peer_mac[7:0];
            6: hb=LOCAL_MAC[47:40]; 7: hb=LOCAL_MAC[39:32]; 8: hb=LOCAL_MAC[31:24]; 9: hb=LOCAL_MAC[23:16];
            10: hb=LOCAL_MAC[15:8]; 11: hb=LOCAL_MAC[7:0];
            12: hb=8'h08; 13: hb=8'h00; 14: hb=8'h45; 15: hb=8'h00; 16: hb=iplen[15:8]; 17: hb=iplen[7:0];
            18: hb=8'h00; 19: hb=8'h00; 20: hb=8'h40; 21: hb=8'h00; 22: hb=8'h40; 23: hb=8'h11;
            24: hb=csum[15:8]; 25: hb=csum[7:0];
            26: hb=LOCAL_IP[31:24]; 27: hb=LOCAL_IP[23:16]; 28: hb=LOCAL_IP[15:8]; 29: hb=LOCAL_IP[7:0];
            30: hb=peer_ip[31:24]; 31: hb=peer_ip[23:16]; 32: hb=peer_ip[15:8]; 33: hb=peer_ip[7:0];
            34: hb=LOCAL_PORT[15:8]; 35: hb=LOCAL_PORT[7:0]; 36: hb=peer_port[15:8]; 37: hb=peer_port[7:0];
            38: hb=udplen[15:8]; 39: hb=udplen[7:0];
            default: hb=8'h00;                                   // 40,41: UDP checksum 0
        endcase
    end
    assign d_re=(st==S_PAY)&&d_valid;
    wire [15:0] padn=(L<16'd18)?(16'd18-L):16'd0;
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            st<=S_IDLE; k<=0; L<=0; crc<=32'hFFFFFFFF; csum<=0; len_re<=0; tx_en<=0; txd<=0; n_sent<=0; underrun<=0;
        end else begin
            len_re<=0;
            case(st)
            S_IDLE: begin tx_en<=0;
                if(len_valid&&peer_valid&&!len_re) begin L<=len_data; len_re<=1; k<=0; st<=S_WAIT; end
            end
            S_WAIT: begin
                csum<=~s2;                                       // L and the peer are stable here
                if({4'd0,d_level}>=L) begin k<=0; st<=S_PRE; end
            end
            S_PRE: begin tx_en<=1; txd<=(k==7)?8'hD5:8'h55;
                if(k==7) begin k<=0; crc<=32'hFFFFFFFF; st<=S_HDR; end else k<=k+1'b1;
            end
            S_HDR: begin txd<=hb; crc<=crc8(crc,hb);
                if(k==41) begin k<=0; st<=(L==0)?S_PAD:S_PAY; end else k<=k+1'b1;
            end
            S_PAY: begin
                if(!d_valid) underrun<=1;
                txd<=d_data; crc<=crc8(crc,d_data);
                if(k==L-1) begin k<=0; st<=(padn!=0)?S_PAD:S_FCS; end else k<=k+1'b1;
            end
            S_PAD: begin txd<=8'h00; crc<=crc8(crc,8'h00);
                if(k==padn-1) begin k<=0; st<=S_FCS; end else k<=k+1'b1;
            end
            S_FCS: begin txd<=~crc[k[1:0]*8+:8];
                if(k==3) begin k<=0; st<=S_IFG; n_sent<=n_sent+1'b1; end else k<=k+1'b1;
            end
            default: begin tx_en<=0; txd<=0;                    // S_IFG
                if(k==11) begin k<=0; st<=S_IDLE; end else k<=k+1'b1;
            end
            endcase
        end
    end
endmodule
