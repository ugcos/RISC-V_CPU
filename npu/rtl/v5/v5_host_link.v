`timescale 1ns/1ps
// V5 host link: binary command protocol over UART (see docs in reports/H-A).
// Request : A5 5A | cmd | tag | addr[4] | len[4] | payload | crc32[4]
// Response: A5 5A | cmd|0x80 | tag | status | value[4] | payload | crc32[4]
// Little endian. CRC32 = IEEE 802.3 (reflected 0xEDB88320, init/xorout
// 0xFFFFFFFF) over cmd .. end of payload. Stop-and-wait: one request, one
// response. A request whose CRC fails is answered with status 1 and has no
// side effect (WRITE data is staged on chip and only committed after CRC).
// cmd 01 PING     -> value = ID
// cmd 02 WRITE    addr (32-B aligned), len 1..BUF_BYTES, payload len bytes
// cmd 03 READ     addr (32-B aligned), len 1..BUF_BYTES -> payload len bytes
// cmd 05 REGRD    addr = register -> value
// cmd 06 REGWR    addr = register, payload 4 bytes = value
// cmd 08 DDRCRC   addr (32-B aligned), len bytes (multiple of 32) -> value = CRC32
// status: 0 ok, 1 crc, 2 bad cmd, 3 bad addr/len, 4 DDR resp error, 5 busy
module v5_host_link #(
    parameter BUF_LINES=128, parameter LEN_W=24,
    parameter [31:0] ID=32'h56354841,       // "V5HA"
    parameter [31:0] DDR_LIMIT=32'h10000000, // 256 MiB window used by V5
    parameter [24:0] RX_TIMEOUT=25'd18750000 // 0.2 s at 93.75 MHz
) (
    input wire clk, input wire rst_n,
    // byte streams
    input wire rx_valid, input wire [7:0] rx_data, input wire rx_ferr,
    output reg tx_valid, input wire tx_ready, output reg [7:0] tx_data,
    output wire link_idle,                  // between requests, TX idle
    input wire ddr_ready, input wire ddr_busy, // ddr_busy: another user owns the DMA
    // register bus (rdata combinational from the top)
    output reg reg_we, output reg reg_re, output reg [15:0] reg_addr,
    output reg [31:0] reg_wdata, input wire [31:0] reg_rdata,
    // DMA (shared with the bench through a mux in the top)
    output reg own,                         // host link owns the DMA
    output reg rd_cmd_valid, input wire rd_cmd_ready,
    output reg [31:0] rd_cmd_addr, output reg [LEN_W-1:0] rd_cmd_lines,
    input wire rd_valid, input wire [255:0] rd_data, output wire rd_ready,
    input wire rd_idle,
    output reg wr_cmd_valid, input wire wr_cmd_ready,
    output reg [31:0] wr_cmd_addr, output reg [LEN_W-1:0] wr_cmd_lines,
    output reg wr_valid, input wire wr_ready,
    output reg [255:0] wr_data, output reg [31:0] wr_strb,
    input wire wr_idle, input wire dma_err, output reg dma_clear,
    // statistics
    output reg [15:0] st_ok, output reg [15:0] st_crc, output reg [15:0] st_drop,
    output reg [15:0] st_ferr, output reg [15:0] st_tmo
);
    localparam BUF_BYTES=BUF_LINES*32;
    localparam LA=$clog2(BUF_LINES);
    function [31:0] crc8;
        input [31:0] c; input [7:0] d;
        integer i; reg [31:0] x;
        begin
            x=c^{24'd0,d};
            for(i=0;i<8;i=i+1) x=x[0]?((x>>1)^32'hEDB88320):(x>>1);
            crc8=x;
        end
    endfunction

    // staging buffer, one 256-bit line per entry (DRM, registered read)
    reg [255:0] buf_mem [0:BUF_LINES-1];
    reg [LA-1:0] b_waddr, b_raddr; reg b_we; reg [255:0] b_wdata; reg [255:0] b_q;
    always @(posedge clk) begin
        if(b_we) buf_mem[b_waddr]<=b_wdata;
        b_q<=buf_mem[b_raddr];
`ifndef SYNTHESIS
        // NORMAL_WRITE DRM: a same-address read during a write is undefined.
        // Poison it; every consumed b_q is compared byte for byte by the TB.
        if(b_we&&b_waddr==b_raddr) b_q<={256{1'bx}};
`endif
    end
    reg [31:0] b_strb_last;   // strobe of the last partial line (WRITE)

    localparam [4:0] S_SYNC0=0,S_SYNC1=1,S_HDR=2,S_PAY=3,S_CRC=4,S_EXEC=5,
        S_WR_RD=6,S_WR_WAIT=7,S_WR_PUSH=8,S_WR_DONE=9,S_RD_RUN=10,
        S_CRC_RUN=11,S_RESP=12,S_TX_PAY=13,S_TX_CRC=14,S_TX_FLUSH=15,S_REG=16,
        S_RD_FILL=17,S_REG2=18;
    reg [4:0] st;
    reg [7:0] cmd, tag, status;
    reg [31:0] addr, len, value, crc, rx_crc;
    reg [3:0] hcnt;                      // header / crc byte counter
    reg [LEN_W+5:0] pcnt;                // payload byte counter
    reg [255:0] asm_line;
    reg [24:0] tmo;
    reg [LEN_W-1:0] lines, lcnt;
    reg [4:0] bsel;                      // byte within line
    reg [31:0] dcrc;                     // DDR CRC accumulator
    reg [255:0] dline; reg dline_v;
    reg [3:0] rcnt;                      // response header byte counter
    assign link_idle=(st==S_SYNC0)&&!tx_valid;
    assign rd_ready=own&&((st==S_RD_RUN)||((st==S_CRC_RUN)&&!dline_v));

    wire is_write=(cmd==8'h02), is_regwr=(cmd==8'h06);
    wire [31:0] pay_len=is_write?len:(is_regwr?32'd4:32'd0);
    wire [32:0] end_addr={1'b0,addr}+{1'b0,len};
    wire addr_ok=(addr[4:0]==0)&&(len!=0)&&(end_addr<={1'b0,DDR_LIMIT});
    wire buf_ok=(len<=BUF_BYTES);

    // response byte source
    reg [7:0] rbyte;
    always @* begin
        case(rcnt)
            0: rbyte=8'hA5; 1: rbyte=8'h5A; 2: rbyte=cmd|8'h80; 3: rbyte=tag;
            4: rbyte=status; 5: rbyte=value[7:0]; 6: rbyte=value[15:8];
            7: rbyte=value[23:16]; default: rbyte=value[31:24];
        endcase
    end

    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            st<=S_SYNC0; cmd<=0; tag<=0; status<=0; addr<=0; len<=0; value<=0;
            crc<=32'hffffffff; rx_crc<=0; hcnt<=0; pcnt<=0; asm_line<=0; tmo<=0;
            lines<=0; lcnt<=0; bsel<=0; dcrc<=0; dline<=0; dline_v<=0; rcnt<=0;
            tx_valid<=0; tx_data<=0; reg_we<=0; reg_re<=0; reg_addr<=0; reg_wdata<=0;
            own<=0; rd_cmd_valid<=0; rd_cmd_addr<=0; rd_cmd_lines<=0;
            wr_cmd_valid<=0; wr_cmd_addr<=0; wr_cmd_lines<=0; wr_valid<=0;
            wr_data<=0; wr_strb<=0; dma_clear<=0;
            b_we<=0; b_waddr<=0; b_raddr<=0; b_wdata<=0; b_strb_last<=0;
            st_ok<=0; st_crc<=0; st_drop<=0; st_ferr<=0; st_tmo<=0;
        end else begin
            b_we<=0; reg_we<=0; reg_re<=0; dma_clear<=0;
            if(rx_ferr) st_ferr<=st_ferr+1'b1;
            // bytes arriving while not receiving are dropped and counted
            if(rx_valid&&(st>S_CRC)) st_drop<=st_drop+1'b1;
            // receive timeout inside a request
            if((st==S_SYNC1)||(st==S_HDR)||(st==S_PAY)||(st==S_CRC)) begin
                if(rx_valid) tmo<=0;
                else if(tmo==RX_TIMEOUT) begin st<=S_SYNC0; tmo<=0; st_tmo<=st_tmo+1'b1; end
                else tmo<=tmo+1'b1;
            end else tmo<=0;
            case(st)
            S_SYNC0: if(rx_valid&&rx_data==8'hA5) st<=S_SYNC1;
            S_SYNC1: if(rx_valid) begin
                if(rx_data==8'h5A) begin st<=S_HDR; hcnt<=0; crc<=32'hffffffff; end
                else if(rx_data!=8'hA5) st<=S_SYNC0;
            end
            S_HDR: if(rx_valid) begin
                crc<=crc8(crc,rx_data);
                case(hcnt)
                    0: cmd<=rx_data; 1: tag<=rx_data;
                    2: addr[7:0]<=rx_data; 3: addr[15:8]<=rx_data;
                    4: addr[23:16]<=rx_data; 5: addr[31:24]<=rx_data;
                    6: len[7:0]<=rx_data; 7: len[15:8]<=rx_data;
                    8: len[23:16]<=rx_data; default: len[31:24]<=rx_data;
                endcase
                hcnt<=hcnt+1'b1; pcnt<=0; b_waddr<=0; asm_line<=0;
                if(hcnt==9) begin
                    hcnt<=0;
                    // an empty WRITE has no payload; an oversize WRITE payload is
                    // consumed without staging and answered with status 3
                    if((cmd==8'h02)&&({rx_data,len[23:0]}==0)) st<=S_CRC;
                    else if(cmd==8'h02||cmd==8'h06) st<=S_PAY;
                    else st<=S_CRC;
                end
            end
            S_PAY: if(rx_valid) begin
                crc<=crc8(crc,rx_data);
                if(is_regwr) reg_wdata[pcnt[1:0]*8+:8]<=rx_data;
                asm_line[pcnt[4:0]*8+:8]<=rx_data;
                if(is_write&&buf_ok&&((pcnt[4:0]==5'd31)||(pcnt==pay_len-1))) begin
                    b_we<=1; b_waddr<=pcnt[LA+4:5]; b_wdata<=asm_line;
                    b_wdata[pcnt[4:0]*8+:8]<=rx_data;
                    asm_line<=0;
                end
                pcnt<=pcnt+1'b1;
                if(pcnt==pay_len-1) begin st<=S_CRC; hcnt<=0; end
            end
            S_CRC: if(rx_valid) begin
                rx_crc[hcnt*8+:8]<=rx_data;
                hcnt<=hcnt+1'b1;
                if(hcnt==3) st<=S_EXEC;
            end
            S_EXEC: begin
                value<=0; rcnt<=0; lines<=(len[LEN_W+4:0]+31)>>5; lcnt<=0;
                b_strb_last<=(len[4:0]==0)?32'hffffffff:((32'h1<<len[4:0])-1'b1);
                if(rx_crc!=~crc) begin status<=1; st_crc<=st_crc+1'b1; st<=S_RESP; end
                else begin
                    status<=0;
                    case(cmd)
                    8'h01: begin value<=ID; st<=S_RESP; end
                    8'h05: begin reg_re<=1; reg_addr<=addr[15:0]; st<=S_REG; end
                    8'h06: begin reg_we<=1; reg_addr<=addr[15:0]; st<=S_RESP; end
                    8'h02, 8'h03, 8'h08: begin
                        if(!addr_ok||((cmd!=8'h08)&&!buf_ok)||((cmd==8'h08)&&(len[4:0]!=0))) begin status<=3; st<=S_RESP; end
                        else if(!ddr_ready||ddr_busy) begin status<=5; st<=S_RESP; end
                        else begin
                            own<=1; dma_clear<=1;
                            if(cmd==8'h02) begin
                                wr_cmd_valid<=1; wr_cmd_addr<=addr;
                                wr_cmd_lines<=(len[LEN_W+4:0]+31)>>5;
                                b_raddr<=0; st<=S_WR_RD;
                            end else begin
                                rd_cmd_valid<=1; rd_cmd_addr<=addr;
                                rd_cmd_lines<=(len[LEN_W+4:0]+31)>>5;
                                b_waddr<=0; dcrc<=32'hffffffff; dline_v<=0; bsel<=0;
                                st<=(cmd==8'h03)?S_RD_RUN:S_CRC_RUN;
                            end
                        end
                    end
                    default: begin status<=2; st<=S_RESP; end
                    endcase
                end
            end
            // two clocks: some register sources (perf RAM) have a registered read
            S_REG: st<=S_REG2;
            S_REG2: begin value<=reg_rdata; st<=S_RESP; end
            // WRITE commit: buffer line -> DMA write stream (one line per 3 cycles)
            S_WR_RD: begin
                if(wr_cmd_valid&&wr_cmd_ready) wr_cmd_valid<=0;
                st<=S_WR_WAIT;           // b_q valid next cycle
            end
            S_WR_WAIT: begin
                if(wr_cmd_valid&&wr_cmd_ready) wr_cmd_valid<=0;
                wr_valid<=1; wr_data<=b_q;
                wr_strb<=(lcnt==lines-1'b1)?b_strb_last:32'hffffffff;
                st<=S_WR_PUSH;
            end
            S_WR_PUSH: begin
                if(wr_cmd_valid&&wr_cmd_ready) wr_cmd_valid<=0;
                if(wr_ready) begin
                    wr_valid<=0;
                    if(lcnt==lines-1'b1) st<=S_WR_DONE;
                    else begin lcnt<=lcnt+1'b1; b_raddr<=b_raddr+1'b1; st<=S_WR_RD; end
                end
            end
            S_WR_DONE: begin
                if(wr_cmd_valid&&wr_cmd_ready) wr_cmd_valid<=0;
                if(!wr_cmd_valid&&wr_idle) begin
                    own<=0; if(dma_err) status<=4; st<=S_RESP;
                end
            end
            // READ: DMA read stream -> buffer
            S_RD_RUN: begin
                if(rd_cmd_valid&&rd_cmd_ready) rd_cmd_valid<=0;
                if(rd_valid) begin
                    b_we<=1; b_waddr<=lcnt[LA-1:0]; b_wdata<=rd_data;
                    lcnt<=lcnt+1'b1;
                    if(lcnt==lines-1'b1) st<=S_RD_FILL;
                end
            end
            S_RD_FILL: if(rd_idle) begin
                own<=0; if(dma_err) status<=4;
                value<=len; b_raddr<=0; st<=S_RESP;
            end
            // DDRCRC: bytewise CRC over the read stream (32 cycles per line)
            S_CRC_RUN: begin
                if(rd_cmd_valid&&rd_cmd_ready) rd_cmd_valid<=0;
                if(!dline_v) begin
                    if(rd_valid) begin dline<=rd_data; dline_v<=1; bsel<=0; end
                end else begin
                    dcrc<=crc8(dcrc,dline[bsel*8+:8]);
                    bsel<=bsel+1'b1;
                    if(bsel==31) begin
                        dline_v<=0; lcnt<=lcnt+1'b1;
                        if(lcnt==lines-1'b1) st<=S_TX_FLUSH;
                    end
                end
            end
            S_TX_FLUSH: if(rd_idle) begin   // reused: end of DDRCRC
                own<=0; if(dma_err) status<=4;
                value<=~dcrc; st<=S_RESP;
            end
            // ---------------- response ----------------
            S_RESP: begin
                if(!tx_valid) begin
                    if(rcnt==0) crc<=32'hffffffff;
                    tx_valid<=1; tx_data<=rbyte;
                    if(rcnt>=2) crc<=crc8((rcnt==2)?32'hffffffff:crc,rbyte);
                end else if(tx_ready) begin
                    tx_valid<=0;
                    rcnt<=rcnt+1'b1;
                    if(rcnt==8) begin
                        rcnt<=0; pcnt<=0; bsel<=0;
                        if(cmd==8'h03&&status==0) begin b_raddr<=0; st<=S_TX_PAY; end
                        else st<=S_TX_CRC;
                    end
                end
            end
            S_TX_PAY: begin
                // b_q holds line b_raddr one cycle after b_raddr is set
                if(!tx_valid) begin
                    if(rcnt==0) rcnt<=1;     // wait one cycle for b_q
                    else begin
                        tx_valid<=1; tx_data<=b_q[pcnt[4:0]*8+:8];
                        crc<=crc8(crc,b_q[pcnt[4:0]*8+:8]);
                    end
                end else if(tx_ready) begin
                    tx_valid<=0; rcnt<=1;
                    pcnt<=pcnt+1'b1;
                    if(pcnt[4:0]==5'd31) begin b_raddr<=b_raddr+1'b1; rcnt<=0; end
                    if(pcnt==len-1) begin rcnt<=0; st<=S_TX_CRC; end
                end
            end
            S_TX_CRC: begin
                if(!tx_valid) begin
                    tx_valid<=1;
                    tx_data<=(~crc)>>(rcnt*8);
                end else if(tx_ready) begin
                    tx_valid<=0; rcnt<=rcnt+1'b1;
                    if(rcnt==3) begin
                        rcnt<=0; st<=S_SYNC0;
                        if(status==0) st_ok<=st_ok+1'b1;
                    end
                end
            end
            default: st<=S_SYNC0;
            endcase
        end
    end
endmodule
