`timescale 1ns/1ps
// Ethernet II / IPv4 / UDP receive filter (GMII byte stream from v5_rgmii_io, 125 MHz).
// Accepts only: preamble+SFD, destination MAC = LOCAL_MAC, EtherType 0x0800, IPv4 with IHL=5,
// no fragmentation, protocol 17, destination IP = LOCAL_IP, UDP destination port = LOCAL_PORT,
// UDP length 9..1480, frame long enough for the payload, no RX_ER, FCS correct (CRC residue).
// The UDP checksum is ignored. Payload bytes go to the FIFO write port as they arrive and are
// committed at the end of a good frame, otherwise rolled back (abort); a FIFO overflow also aborts.
// fifo_wd[8] marks the last payload byte of the datagram (one datagram = one v5proto request).
// The sender (MAC, IP, UDP port) of the last good frame is kept for the reply.
module v5_eth_rx #(parameter [47:0] LOCAL_MAC=48'h02_00_00_56_35_01, parameter [31:0] LOCAL_IP=32'hC0A8010B,
                   parameter [15:0] LOCAL_PORT=16'd5005) (
    input wire clk, input wire rst_n,
    input wire rx_dv, input wire rx_er, input wire [7:0] rxd,
    output reg fifo_we, output reg [8:0] fifo_wd, output reg fifo_commit, output reg fifo_abort, input wire fifo_full,
    output reg [47:0] peer_mac, output reg [31:0] peer_ip, output reg [15:0] peer_port, output reg peer_valid,
    output reg [15:0] n_good, output reg [15:0] n_drop,
    // 32-bit modulo counters, cleared by the same RX reset as n_drop.
    // Exactly one reason per n_drop: RX_ER > FIFO > length > header > CRC > other.
    // Preamble rejects are separate: the legacy n_drop never counted these.
    output reg [31:0] drop_crc, drop_header, drop_rx_er, drop_length, drop_fifo, drop_other, drop_preamble,
    // RXD2: independent CRC-residue count and eight per-field frame counts.
    // field_counts word 0..7: MAC, EtherType, version, IHL, fragment, protocol, IP, port.
    output reg [31:0] crc_any, output reg [255:0] field_counts,
    output reg [159:0] frame_snapshot,
    // RXD3: one armed frame, held until the next request; no influence on RX.
    input wire capture_rst_n, input wire capture_req, output reg capture_ack,
    output reg [191:0] capture_record,
    input wire capture_rclk, input wire [8:0] capture_raddr, output wire [31:0] capture_rdata
);
    function [31:0] crc8; input [31:0] c; input [7:0] d; integer i; reg [31:0] x; begin
        x=c^{24'd0,d}; for(i=0;i<8;i=i+1) x=x[0]?((x>>1)^32'hEDB88320):(x>>1); crc8=x; end endfunction
    localparam S_IDLE=2'd0, S_PRE=2'd1, S_FRAME=2'd2, S_SKIP=2'd3;
    reg [1:0] st; reg [10:0] n; reg [31:0] crc; reg ok, ovf, er;
    reg [47:0] smac; reg [31:0] sip; reg [15:0] sport, ulen, plen;
    reg dv_q;
    reg bad_ulen;
    reg [7:0] field_fail;
    reg [31:0] first_bad, frame_seq;
    reg [7:0] fail_now, expected_byte, field_id;
    integer fc;
    // Observers never gate the original parser, payload writes or commit predicate.
    // Evaluate every checked byte even after an earlier header failure.
    always @* begin
        fail_now=0; expected_byte=0; field_id=0;
        case(n)
            0: begin expected_byte=LOCAL_MAC[47:40]; fail_now[0]=(rxd!=expected_byte); end
            1: begin expected_byte=LOCAL_MAC[39:32]; fail_now[0]=(rxd!=expected_byte); end
            2: begin expected_byte=LOCAL_MAC[31:24]; fail_now[0]=(rxd!=expected_byte); end
            3: begin expected_byte=LOCAL_MAC[23:16]; fail_now[0]=(rxd!=expected_byte); end
            4: begin expected_byte=LOCAL_MAC[15:8]; fail_now[0]=(rxd!=expected_byte); end
            5: begin expected_byte=LOCAL_MAC[7:0]; fail_now[0]=(rxd!=expected_byte); end
            12: begin expected_byte=8'h08; fail_now[1]=(rxd!=expected_byte); end
            13: begin expected_byte=8'h00; fail_now[1]=(rxd!=expected_byte); end
            14: begin expected_byte=8'h45; fail_now[2]=(rxd[7:4]!=4'h4); fail_now[3]=(rxd[3:0]!=4'h5); end
            20: begin expected_byte=0; fail_now[4]=(rxd[5:0]!=0)||rxd[7]; end
            21: begin expected_byte=0; fail_now[4]=(rxd!=0); end
            23: begin expected_byte=8'h11; fail_now[5]=(rxd!=expected_byte); end
            30: begin expected_byte=LOCAL_IP[31:24]; fail_now[6]=(rxd!=expected_byte); end
            31: begin expected_byte=LOCAL_IP[23:16]; fail_now[6]=(rxd!=expected_byte); end
            32: begin expected_byte=LOCAL_IP[15:8]; fail_now[6]=(rxd!=expected_byte); end
            33: begin expected_byte=LOCAL_IP[7:0]; fail_now[6]=(rxd!=expected_byte); end
            36: begin expected_byte=LOCAL_PORT[15:8]; fail_now[7]=(rxd!=expected_byte); end
            37: begin expected_byte=LOCAL_PORT[7:0]; fail_now[7]=(rxd!=expected_byte); end
            default: ;
        endcase
        if(fail_now[0]) field_id=1;
        else if(fail_now[1]) field_id=2;
        else if(fail_now[2]) field_id=3;
        else if(fail_now[3]) field_id=4;
        else if(fail_now[4]) field_id=5;
        else if(fail_now[5]) field_id=6;
        else if(fail_now[6]) field_id=7;
        else if(fail_now[7]) field_id=8;
    end
    wire in_pay=(n>=11'd42)&&(n<11'd42+plen);
    wire [159:0] end_record={{5'd0,n,ulen},crc,first_bad,
        {19'd0,(ok&&!ovf&&!er&&(n>=11'd46+plen)&&(n>=11'd64)&&(crc==32'hDEBB20E3)),
        (bad_ulen||(n<11'd46+plen)||(n<11'd64)),ovf,er,(crc!=32'hDEBB20E3),field_fail},
        (frame_seq+32'd1)};
    reg capture_active, capture_truncated;
    reg [11:0] capture_count;
    wire capture_write=(st==S_FRAME)&&rx_dv&&capture_active&&(capture_count<12'd2048);
    // Four byte lanes infer synchronous dual-clock RAMs. Byte 4*k is word[k][7:0].
    // There is deliberately no RAM reset. Only capture_count valid bytes are exposed.
    genvar cb;
    generate for(cb=0;cb<4;cb=cb+1) begin: capture_bytes
        localparam [1:0] LANE=cb;
        reg [7:0] mem [0:511];
        reg [7:0] rd;
        always @(posedge clk)
            if(capture_write&&(capture_count[1:0]==LANE)) mem[capture_count[10:2]]<=rxd;
        always @(posedge capture_rclk) rd<=mem[capture_raddr];
        assign capture_rdata[cb*8+:8]=rd;
    end endgenerate
    // capture_req is already synchronized. A request arriving mid-frame waits
    // for the next SFD. Ack changes only after bytes AND metadata are immutable.
    always @(posedge clk or negedge capture_rst_n) begin
        if(!capture_rst_n) begin
            capture_ack<=0; capture_record<=0; capture_active<=0;
            capture_count<=0; capture_truncated<=0;
        end else begin
            if((st==S_PRE)&&rx_dv&&(rxd==8'hD5)&&(capture_req!=capture_ack)) begin
                capture_active<=1; capture_count<=0; capture_truncated<=0;
            end
            if((st==S_FRAME)&&capture_active) begin
                if(rx_dv) begin
                    if(capture_count<12'd2048) capture_count<=capture_count+1'b1;
                    else capture_truncated<=1;
                end else begin
                    capture_record<={{18'd0,(n==11'h7FF),capture_truncated,capture_count},end_record};
                    capture_ack<=capture_req; capture_active<=0;
                end
            end
        end
    end
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            st<=S_IDLE; n<=0; crc<=32'hFFFFFFFF; ok<=0; ovf<=0; er<=0; smac<=0; sip<=0; sport<=0; ulen<=0; plen<=0; dv_q<=0;
            fifo_we<=0; fifo_wd<=0; fifo_commit<=0; fifo_abort<=0;
            peer_mac<=0; peer_ip<=0; peer_port<=0; peer_valid<=0; n_good<=0; n_drop<=0;
            bad_ulen<=0;
            drop_crc<=0; drop_header<=0; drop_rx_er<=0; drop_length<=0;
            drop_fifo<=0; drop_other<=0; drop_preamble<=0;
            crc_any<=0; field_counts<=0; frame_snapshot<=0;
            field_fail<=0; first_bad<=0; frame_seq<=0;
        end else begin
            dv_q<=rx_dv; fifo_we<=0; fifo_commit<=0; fifo_abort<=0;
            case(st)
            S_IDLE: if(rx_dv&&!dv_q) begin
                if(rxd==8'h55) st<=S_PRE;
                else begin st<=S_SKIP; drop_preamble<=drop_preamble+1'b1; end
            end
            S_PRE: if(!rx_dv) begin st<=S_IDLE; drop_preamble<=drop_preamble+1'b1; end
                   else if(rxd==8'hD5) begin st<=S_FRAME; n<=0; crc<=32'hFFFFFFFF; ok<=1; ovf<=0; er<=0; plen<=0; bad_ulen<=0;
                       field_fail<=0; first_bad<=0; end
                   else if(rxd!=8'h55) begin st<=S_SKIP; drop_preamble<=drop_preamble+1'b1; end
            S_FRAME: if(rx_dv) begin
                crc<=crc8(crc,rxd); n<=(n==11'h7FF)?n:n+1'b1;
                if(rx_er) er<=1;
                field_fail<=field_fail|fail_now;
                if(!first_bad[31] && (|fail_now)) first_bad<={1'b1,n[6:0],rxd,expected_byte,field_id};
                case(n)
                    0: ok<=ok&&(rxd==LOCAL_MAC[47:40]);  1: ok<=ok&&(rxd==LOCAL_MAC[39:32]);
                    2: ok<=ok&&(rxd==LOCAL_MAC[31:24]);  3: ok<=ok&&(rxd==LOCAL_MAC[23:16]);
                    4: ok<=ok&&(rxd==LOCAL_MAC[15:8]);   5: ok<=ok&&(rxd==LOCAL_MAC[7:0]);
                    6: smac[47:40]<=rxd; 7: smac[39:32]<=rxd; 8: smac[31:24]<=rxd;
                    9: smac[23:16]<=rxd; 10: smac[15:8]<=rxd; 11: smac[7:0]<=rxd;
                    12: ok<=ok&&(rxd==8'h08); 13: ok<=ok&&(rxd==8'h00);
                    14: ok<=ok&&(rxd==8'h45);
                    20: ok<=ok&&(rxd[5:0]==6'd0)&&!rxd[7];            // MF=0, offset[12:8]=0, reserved=0
                    21: ok<=ok&&(rxd==8'h00);
                    23: ok<=ok&&(rxd==8'h11);
                    26: sip[31:24]<=rxd; 27: sip[23:16]<=rxd; 28: sip[15:8]<=rxd; 29: sip[7:0]<=rxd;
                    30: ok<=ok&&(rxd==LOCAL_IP[31:24]); 31: ok<=ok&&(rxd==LOCAL_IP[23:16]);
                    32: ok<=ok&&(rxd==LOCAL_IP[15:8]);  33: ok<=ok&&(rxd==LOCAL_IP[7:0]);
                    34: sport[15:8]<=rxd; 35: sport[7:0]<=rxd;
                    36: ok<=ok&&(rxd==LOCAL_PORT[15:8]); 37: ok<=ok&&(rxd==LOCAL_PORT[7:0]);
                    38: ulen[15:8]<=rxd;
                    39: begin ulen[7:0]<=rxd; plen<={ulen[15:8],rxd}-16'd8;
                              bad_ulen<=({ulen[15:8],rxd}<=16'd8)||({ulen[15:8],rxd}>16'd1480);
                              ok<=ok&&({ulen[15:8],rxd}>16'd8)&&({ulen[15:8],rxd}<=16'd1480); end
                    default: ;
                endcase
                if(in_pay&&ok) begin
                    if(fifo_full) ovf<=1; else begin fifo_we<=1; fifo_wd<={n==11'd41+plen[10:0],rxd}; end
                end
            end else begin                                   // end of frame: n bytes incl. FCS
                st<=S_IDLE;
                // Raw residue failures include short/errored frames; do not infer
                // an isolated FCS fault when other conditions also failed.
                if(crc!=32'hDEBB20E3) crc_any<=crc_any+1'b1;
                for(fc=0;fc<8;fc=fc+1)
                    if(field_fail[fc]) field_counts[fc*32+:32]<=field_counts[fc*32+:32]+1'b1;
                frame_seq<=frame_seq+1'b1;
                frame_snapshot<=end_record;
                if(ok&&!ovf&&!er&&(n>=11'd46+plen)&&(n>=11'd64)&&(crc==32'hDEBB20E3)) begin
                    fifo_commit<=1; peer_mac<=smac; peer_ip<=sip; peer_port<=sport; peer_valid<=1; n_good<=n_good+1'b1;
                end else begin
                    fifo_abort<=1; n_drop<=n_drop+1'b1;
                    if(er) drop_rx_er<=drop_rx_er+1'b1;
                    else if(ovf) drop_fifo<=drop_fifo+1'b1;
                    else if(bad_ulen||(n<11'd46+plen)||(n<11'd64)) drop_length<=drop_length+1'b1;
                    else if(!ok) drop_header<=drop_header+1'b1;
                    else if(crc!=32'hDEBB20E3) drop_crc<=drop_crc+1'b1;
                    else drop_other<=drop_other+1'b1;
                end
            end
            default: if(!rx_dv) st<=S_IDLE;                  // S_SKIP: wait for the end of a bad preamble
            endcase
        end
    end
endmodule
