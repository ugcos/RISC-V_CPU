// Simulation stand-in for GTP_DRM36K_E1, only the mode pango_exec_ram uses:
// 32-bit ports, DOA_REG=DOB_REG=0 (one clock read latency), byte write enables on B (BWEB[3:0]),
// address row = ADDR[14:5] (1024 x 32 bit per block), INIT_FILE = one 32-bit hex word per line,
// block BLOCK_Y takes lines BLOCK_Y*1024 .. +1023. Parity bits read as 0. Not a vendor model.
module GTP_DRM36K_E1 #(
    parameter GRS_EN="FALSE", parameter integer DATA_WIDTH_A=32, parameter integer DATA_WIDTH_B=32,
    parameter integer RAM_DATA_WIDTH=32, parameter integer RAM_ADDR_WIDTH=10, parameter integer BLOCK_Y=0,
    parameter integer DOA_REG=0, parameter integer DOB_REG=0, parameter INIT_FILE="NONE", parameter INIT_FORMAT="HEX"
) (
    input wire CLKA, CLKB, input wire [15:0] ADDRA, ADDRB, input wire ADDRA_HOLD, ADDRB_HOLD,
    input wire [35:0] DIA, DIB, output reg [35:0] DOA, DOB,
    input wire WEA, WEB, CEA, CEB, RSTA, RSTB, ORCEA, ORCEB, input wire [2:0] CSA, CSB,
    input wire [7:0] BWEA, BWEB, input wire CINA, CINB, INJECT_SBITERR, INJECT_DBITERR,
    output wire ECC_SBITERR, ECC_DBITERR, output wire [8:0] ECC_RDADDR, output wire [7:0] ECC_PARITY,
    output wire COUTA, COUTB
);
    reg [31:0] mem [0:1023];
    reg [31:0] init [0:4095];
    integer i;
    initial begin
        for(i=0;i<1024;i=i+1) mem[i]=32'd0;
        if(INIT_FILE!="NONE") begin
            for(i=0;i<4096;i=i+1) init[i]=32'd0;
            $readmemh(INIT_FILE, init);
            for(i=0;i<1024;i=i+1) mem[i]=init[BLOCK_Y*1024+i];
        end
        DOA=0; DOB=0;
    end
    function [35:0] pk(input [31:0] d); pk={1'b0,d[31:24],1'b0,d[23:16],1'b0,d[15:8],1'b0,d[7:0]}; endfunction
    function [31:0] up(input [35:0] d); up={d[34:27],d[25:18],d[16:9],d[7:0]}; endfunction
    wire [9:0] ra=ADDRA[14:5], rb=ADDRB[14:5];
    wire [31:0] wb=up(DIB);
    always @(posedge CLKA) begin
        if(RSTA) DOA<=0; else if(CEA&&!WEA) DOA<=pk(mem[ra]);
    end
    always @(posedge CLKB) begin
        if(RSTB) DOB<=0;
        else if(CEB&&WEB) begin
            if(BWEB[0]) mem[rb][7:0]<=wb[7:0];
            if(BWEB[1]) mem[rb][15:8]<=wb[15:8];
            if(BWEB[2]) mem[rb][23:16]<=wb[23:16];
            if(BWEB[3]) mem[rb][31:24]<=wb[31:24];
        end else if(CEB) DOB<=pk(mem[rb]);
    end
    assign ECC_SBITERR=0, ECC_DBITERR=0, ECC_RDADDR=0, ECC_PARITY=0, COUTA=0, COUTB=0;
endmodule
