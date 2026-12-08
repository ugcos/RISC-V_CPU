`timescale 1ns/1ps
// P byte subbanks: one wide loader beat, one synchronous scalar compute read.
// Low output byte always corresponds to host_addr; count masks the tail.
module v33_operand_bank #(parameter P_BYTES=4,BYTE_W=8,DEPTH=256)(
 input wire clk,host_we,input wire [31:0] host_addr,
 input wire [P_BYTES*BYTE_W-1:0] host_data,input wire [31:0] host_count,
 input wire compute_en,input wire [31:0] compute_addr,
 output wire [BYTE_W-1:0] compute_data
);
 localparam WORDS=(DEPTH+P_BYTES-1)/P_BYTES,AW=(WORDS<2)?1:$clog2(WORDS);
 localparam LW=(P_BYTES<2)?1:$clog2(P_BYTES);
 reg [LW-1:0] select_q;
 wire [BYTE_W-1:0] lane_q[0:P_BYTES-1];
 genvar g;
 generate for(g=0;g<P_BYTES;g=g+1)begin: k_bank
   reg [BYTE_W-1:0] mem[0:WORDS-1];
   reg [BYTE_W-1:0] q;
   wire [LW-1:0] lane=(g+P_BYTES-host_addr%P_BYTES)%P_BYTES;
   wire [31:0] byte_addr=host_addr+lane;
   wire [AW-1:0] wa=byte_addr/P_BYTES,ra=compute_addr/P_BYTES;
   always @(posedge clk)begin
     if(host_we && lane<host_count && byte_addr<DEPTH)mem[wa]<=host_data[lane*BYTE_W+:BYTE_W];
     if(compute_en)q<=mem[ra];
   end
   assign lane_q[g]=q;
 end endgenerate
 always @(posedge clk)if(compute_en)select_q<=compute_addr%P_BYTES;
 assign compute_data=lane_q[select_q];
`ifndef SYNTHESIS
 always @(posedge clk)if(host_we && (host_count==0 || host_count>P_BYTES || host_addr+host_count>DEPTH))
   $fatal(1,"wide operand write exceeds byte envelope");
`endif
endmodule
