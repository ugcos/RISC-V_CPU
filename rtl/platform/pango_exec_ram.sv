// Single-clock shared executable RAM adapter; only this layer uses Vendor IP.
// I read latency 1 / II1, one held response. D single accepted/held response.
// Same-edge conflicting physical samples are prevented; no collision value used.
// Reset requires prior CPU quiescence; memory contents survive reset.
module pango_exec_ram #(
  parameter integer Bytes=8192,
  parameter logic [31:0] Base=0,
  parameter InitLow="NONE", InitHigh="NONE"
)(
  input wire clk_i,rst_i,
  input wire i_valid_i,
  output wire i_ready_o,
  input wire [31:0] i_addr_i,
  input wire i_id_i,
  output wire i_valid_o,
  input wire i_ready_i,
  output wire [63:0] i_data_o,
  output wire [1:0] i_error_o,
  output wire i_id_o,
  input wire d_valid_i,
  output wire d_ready_o,
  input wire [31:0] d_addr_i,d_data_i,
  input wire d_write_i,
  input wire [3:0] d_mask_i,
  input wire [2:0] d_owner_i,
  output wire d_valid_o,
  input wire d_ready_i,
  output wire [31:0] d_data_o,
  output wire d_error_o,
  output wire [2:0] d_owner_o,
  input wire sync_i,
  output wire sync_o
);
  localparam integer Chunks=Bytes/8192;
  localparam integer RowBits=$clog2(Bytes/8);
  logic i_full_q,d_full_q,i_id_q,d_bank_q;
  logic [2:0] d_owner_q;
  logic [1:0] i_error_q;
  logic d_error_q;
  logic sync_q;
  logic [31:0] i_offset,d_offset;
  logic i_bad,d_bad,i_fire,d_fire,collision;
  integer i_chunk_q,d_chunk_q;
  wire [35:0] qa[Chunks][2],qb[Chunks][2];
  initial begin
    if(Bytes<8192 || (Bytes&(Bytes-1))!=0 || Base%8!=0)
      $fatal(1,"RAM requires power-of-two >=8KiB, aligned Base");
  end
  function automatic [35:0] pack32(input [31:0] d);
    return {1'b0,d[31:24],1'b0,d[23:16],1'b0,d[15:8],1'b0,d[7:0]};
  endfunction
  function automatic [31:0] unpack32(input [35:0] d);
    return {d[34:27],d[25:18],d[16:9],d[7:0]};
  endfunction
  assign i_offset=i_addr_i-Base;
  assign d_offset=d_addr_i-Base;
  assign i_bad=i_addr_i<Base || i_offset>=32'(Bytes) || i_addr_i[2:0]!=0;
  assign d_bad=d_addr_i<Base || d_offset>=32'(Bytes);
  assign d_ready_o=!rst_i && (!d_full_q || d_ready_i);
  assign d_fire=d_valid_i && d_ready_o;
  // D wins simultaneous same-row access. Older accepted A read sampled on the
  // preceding edge and its held output is independent of today's B write.
  assign collision=d_fire && d_write_i && !d_bad && !i_bad &&
    i_offset[31:3]==d_offset[31:3];
  assign i_ready_o=!rst_i && (!i_full_q || i_ready_i) && !collision;
  assign i_fire=i_valid_i && i_ready_o;
  assign i_valid_o=i_full_q && !rst_i;
  assign i_id_o=i_id_q;
  assign i_error_o=i_error_q;
  assign i_data_o={unpack32(qa[i_chunk_q][1]),unpack32(qa[i_chunk_q][0])};
  assign d_valid_o=d_full_q && !rst_i;
  assign d_owner_o=d_owner_q;
  assign d_error_o=d_error_q;
  assign d_data_o=unpack32(qb[d_chunk_q][d_bank_q]);
  // Break the structural request/retire/kill -> D accept -> sync ack loop.
  // Completion is a registered observation of fully drained accepted traffic.
  assign sync_o=sync_q && !rst_i;
  for(genvar c=0;c<Chunks;c++) begin:gen_chunk
    for(genvar b=0;b<2;b++) begin:gen_bank
      wire ce_a=i_fire && !i_bad && (i_offset>>13)==32'(c);
      wire ce_b=d_fire && !d_bad && (d_offset>>13)==32'(c) && d_offset[2]==1'(b);
      GTP_DRM36K_E1 #(.GRS_EN("FALSE"),.DATA_WIDTH_A(32),.DATA_WIDTH_B(32),
        .RAM_DATA_WIDTH(32),.RAM_ADDR_WIDTH(RowBits),.BLOCK_Y(c),
        .DOA_REG(0),.DOB_REG(0),.INIT_FILE(b==0 ? InitLow:InitHigh),.INIT_FORMAT("HEX")) u_ram(
        .CLKA(clk_i),.CLKB(clk_i),.ADDRA({1'b1,i_offset[12:3],5'b0}),
        .ADDRB({1'b1,d_offset[12:3],5'b0}),.ADDRA_HOLD(1'b0),.ADDRB_HOLD(1'b0),
        .DIA(36'b0),.DIB(pack32(d_data_i)),.DOA(qa[c][b]),.DOB(qb[c][b]),
        .WEA(1'b0),.WEB(d_write_i),.CEA(ce_a),.CEB(ce_b),.RSTA(rst_i),.RSTB(rst_i),
        .ORCEA(1'b1),.ORCEB(1'b1),.CSA(3'b0),.CSB(3'b0),.BWEA(8'b0),.BWEB(d_mask_i),
        .CINA(1'b0),.CINB(1'b0),.INJECT_SBITERR(1'b0),.INJECT_DBITERR(1'b0),
        .ECC_SBITERR(),.ECC_DBITERR(),.ECC_RDADDR(),.ECC_PARITY(),.COUTA(),.COUTB());
    end
  end
  always_ff @(posedge clk_i) begin
    if(rst_i) begin
      sync_q<=0;
      i_full_q<=0;d_full_q<=0;i_id_q<=0;d_owner_q<=0;i_error_q<=0;d_error_q<=0;
      i_chunk_q<=0;d_chunk_q<=0;d_bank_q<=0;
    end else begin
      sync_q<=sync_i && !i_full_q && !d_full_q && !i_fire && !d_fire;
      if(i_ready_i) i_full_q<=0;
      if(d_ready_i) d_full_q<=0;
      if(i_fire) begin
        i_full_q<=1;i_id_q<=i_id_i;i_error_q<={2{i_bad}};
        i_chunk_q<=i_bad ? 0:int'(i_offset>>13);
      end
      if(d_fire) begin
        d_full_q<=1;d_owner_q<=d_owner_i;d_error_q<=d_bad;
        d_chunk_q<=d_bad ? 0:int'(d_offset>>13);d_bank_q<=d_offset[2];
      end
    end
  end
endmodule
