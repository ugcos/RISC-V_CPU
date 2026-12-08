`timescale 1ns/1ps
// V5 UART PHY in core_clk. 8N1, baud = clk / div (div >= 4, runtime value).
// RX: two-flop synchroniser, start bit re-checked at half bit, data sampled
// at bit centres, stop bit must be 1 (else frame_err pulse, byte dropped).
module v5_uart_rx (
    input wire clk, input wire rst_n,
    input wire [15:0] div,
    input wire rx,
    output reg valid, output reg [7:0] data,
    output reg frame_err
);
    reg [2:0] sync;
    reg [15:0] cnt;
    reg [3:0] bitn;
    reg [7:0] sh;
    reg busy;
    wire rxs = sync[2];
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            sync<=3'b111; cnt<=0; bitn<=0; sh<=0; busy<=0;
            valid<=0; data<=0; frame_err<=0;
        end else begin
            sync<={sync[1:0],rx};
            valid<=0; frame_err<=0;
            if(!busy) begin
                if(!rxs) begin busy<=1; bitn<=0; cnt<={1'b0,div[15:1]}; end
            end else if(cnt!=0) cnt<=cnt-1'b1;
            else begin
                cnt<=div-1'b1;
                if(bitn==0) begin
                    if(rxs) busy<=0;           // glitch, not a start bit
                    else bitn<=1;
                end else if(bitn<=8) begin
                    sh<={rxs,sh[7:1]}; bitn<=bitn+1'b1;
                end else begin
                    busy<=0;
                    if(rxs) begin valid<=1; data<=sh; end
                    else frame_err<=1;
                end
            end
        end
    end
endmodule

module v5_uart_tx (
    input wire clk, input wire rst_n,
    input wire [15:0] div,
    input wire valid, output wire ready, input wire [7:0] data,
    output reg tx
);
    reg [15:0] cnt;
    reg [3:0] bitn;
    reg [8:0] sh;
    reg busy;
    assign ready=!busy;
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin tx<=1; cnt<=0; bitn<=0; sh<=9'h1ff; busy<=0; end
        else if(!busy) begin
            tx<=1;
            if(valid) begin busy<=1; sh<={data,1'b0}; bitn<=0; cnt<=0; end
        end else if(cnt!=0) cnt<=cnt-1'b1;
        else begin
            cnt<=div-1'b1;
            if(bitn==10) begin busy<=0; tx<=1; end
            else begin tx<=sh[0]; sh<={1'b1,sh[8:1]}; bitn<=bitn+1'b1; end
        end
    end
endmodule
