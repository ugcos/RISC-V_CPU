`timescale 1ns/1ps
// Wrap acc+bias at ACC_W bits; scale the COMPLETE signed sum; half-up
// arithmetic shift; ReLU; INT8 saturation. mult is an unsigned nonnegative
// scale factor; MULT_W is a checked narrowing (494450 is valid at default).
module v32_requant #(
    parameter ACC_W=32,parameter MULT_W=20,parameter QUANT_W=8,parameter SHIFT_W=5
)(
    input wire clk,rst_n,clear,in_valid,
    input wire [ACC_W-1:0] acc,bias,mult,
    input wire [SHIFT_W-1:0] shift,
    input wire relu,
    output reg out_valid,
    output reg [QUANT_W-1:0] quantized,
    output reg [ACC_W-1:0] raw
);
    localparam PROD_W=ACC_W+MULT_W;
    localparam SCALE_W=PROD_W+1;
    localparam signed [SCALE_W-1:0] Q_MAX=(1 << (QUANT_W-1))-1;
    localparam signed [SCALE_W-1:0] Q_MIN=-(1 << (QUANT_W-1));
    reg [2:0] valid;
    reg signed [ACC_W-1:0] sum1;
    reg [MULT_W-1:0] mult1;
    reg signed [PROD_W-1:0] prod2;
    reg signed [SCALE_W-1:0] scaled3;
    reg [SHIFT_W-1:0] shift1,shift2;
    reg relu1,relu2,relu3;
    reg [ACC_W-1:0] raw2,raw3;
    wire signed [SCALE_W-1:0] prod_extended={{(SCALE_W-PROD_W){prod2[PROD_W-1]}},prod2};
    wire signed [SCALE_W-1:0] one={{(SCALE_W-1){1'b0}},1'b1};
    wire signed [SCALE_W-1:0] rounding=(shift2==0)?{SCALE_W{1'b0}}:(one<<<(shift2-1'b1));
    wire [ACC_W-1:0] expanded_mult={{(ACC_W-MULT_W){1'b0}},mult[MULT_W-1:0]};
    // synthesis translate_off
    initial begin
        if(MULT_W<1 || MULT_W>ACC_W || QUANT_W<2 || ACC_W<QUANT_W)
            $fatal(1,"FAIL requant invalid width parameters");
    end
    always @(posedge clk)begin
        if(rst_n && !clear && in_valid && mult!==expanded_mult)
            $fatal(1,"FAIL requant mult exceeds unsigned MULT_W=%0d mult=%h",MULT_W,mult);
    end
    // synthesis translate_on
    always @(posedge clk or negedge rst_n)begin
        if(!rst_n)begin
            valid<=0;out_valid<=0;quantized<=0;raw<=0;
            sum1<=0;mult1<=0;prod2<=0;scaled3<=0;shift1<=0;shift2<=0;
            relu1<=0;relu2<=0;relu3<=0;raw2<=0;raw3<=0;
        end else if(clear)begin valid<=0;out_valid<=0;end
        else begin
            valid<={valid[1:0],in_valid};out_valid<=valid[2];
            if(in_valid)begin sum1<=acc+bias;mult1<=mult[MULT_W-1:0];shift1<=shift;relu1<=relu;end
            if(valid[0])begin prod2<=sum1*$signed({1'b0,mult1});shift2<=shift1;relu2<=relu1;raw2<=sum1;end
            if(valid[1])begin scaled3<=(prod_extended+rounding)>>>shift2;relu3<=relu2;raw3<=raw2;end
            if(valid[2])begin
                raw<=raw3;
                if(relu3 && scaled3<0)quantized<=0;
                else if(scaled3>Q_MAX)quantized<=Q_MAX[QUANT_W-1:0];
                else if(scaled3<Q_MIN)quantized<=Q_MIN[QUANT_W-1:0];
                else quantized<=scaled3[QUANT_W-1:0];
            end
        end
    end
endmodule
