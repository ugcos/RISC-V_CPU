`timescale 1ns/1ps
module tb_csr_file;
  logic clk=0;
  always #5 clk=~clk;
  logic rst=1,valid=0,commit=0,source_nonzero=0,trap=0,mret=0;
  logic [11:0] addr=0;
  logic [2:0] fn=1;
  logic [31:0] source=0,trap_pc=0,trap_cause=0,trap_tval=0;
  logic [1:0] retire=0;
  logic [63:0] time_value=64'h123456789abcdef0;
  logic irq_s=0,irq_t=0,irq_e=0;
  wire [31:0] value,trap_vector,exception_pc;
  wire illegal,irq;
  wire [4:0] irq_cause;
  integer checks=0;
  csr_file #(.TrapEntry(32'h100)) u_dut(.clk_i(clk),.rst_i(rst),
    .valid_i(valid),.commit_i(commit),.address_i(addr),.function_i(fn),
    .source_i(source),.source_nonzero_i(source_nonzero),.value_o(value),.illegal_o(illegal),
    .retire_count_i(retire),.trap_i(trap),.trap_pc_i(trap_pc),.trap_cause_i(trap_cause),
    .trap_tval_i(trap_tval),.mret_i(mret),.time_i(time_value),
    .irq_software_i(irq_s),.irq_timer_i(irq_t),.irq_external_i(irq_e),
    .irq_o(irq),.irq_cause_o(irq_cause),.trap_vector_o(trap_vector),.exception_pc_o(exception_pc));
  task automatic tick;@(posedge clk);#1;endtask
  task automatic read_csr(input [11:0] address,input [31:0] expected);
    @(negedge clk);valid=1;commit=0;addr=address;fn=2;source_nonzero=0;source=0;
    #1;if(illegal||value!==expected) $fatal(1,"CSR read %h got=%h expected=%h illegal=%b",address,value,expected,illegal);checks++;
  endtask
  task automatic write_csr(input [11:0] address,input [31:0] data);
    @(negedge clk);valid=1;commit=1;addr=address;fn=1;source_nonzero=1;source=data;
    #1;if(illegal) $fatal(1,"CSR legal write rejected %h",address);
    tick();@(negedge clk);commit=0;valid=0;checks++;
  endtask
  function automatic logic exists(input [11:0] a);
    case(a)
      12'h300,12'h310,12'h301,12'h304,12'h344,12'h305,12'h320,
      12'h340,12'h341,12'h342,12'h343,12'hb00,12'hb80,12'hb02,12'hb82,
      12'hc00,12'hc80,12'hc01,12'hc81,12'hc02,12'hc82,
      12'hf11,12'hf12,12'hf13,12'hf14,12'hf15:return 1;
      default:return (a>=12'hb03&&a<=12'hb1f)||(a>=12'hb83&&a<=12'hb9f)||
        (a>=12'h323&&a<=12'h33f)||(a>=12'hc03&&a<=12'hc1f)||(a>=12'hc83&&a<=12'hc9f);
    endcase
  endfunction
  initial begin
    repeat(2) @(negedge clk);rst=0;
    read_csr(12'h301,32'h40001100);read_csr(12'h300,32'h1800);read_csr(12'h305,32'h100);
    write_csr(12'h320,5); // deterministic counter tests freeze both counters
    write_csr(12'hb00,0);write_csr(12'hb80,0);write_csr(12'hb02,0);write_csr(12'hb82,0);
    write_csr(12'h301,'1);read_csr(12'h301,32'h40001100);
    write_csr(12'h310,'1);read_csr(12'h310,0);
    write_csr(12'h305,32'h1237);read_csr(12'h305,32'h1234);
    write_csr(12'h341,32'h246b);read_csr(12'h341,32'h2468);
    write_csr(12'h342,32'hffffffff);read_csr(12'h342,0);
    write_csr(12'h340,32'h12345678);read_csr(12'h340,32'h12345678);
    // All six CSR instruction functions; zero-value source with nonzero rs1
    // still requests a write, which is illegal on read-only encoded addresses.
    for(int f=1;f<8;f++) if(f!=4) begin
      write_csr(12'h340,32'hff00ff00);
      @(negedge clk);valid=1;commit=1;addr=12'h340;fn=3'(f);source_nonzero=1;source=32'h0f0f0f0f;
      #1;if(illegal||value!==32'hff00ff00) $fatal(1,"CSR old-value");tick();
      @(negedge clk);commit=0;
      case(f%4)
        1:read_csr(12'h340,32'h0f0f0f0f);
        2:read_csr(12'h340,32'hff0fff0f);
        3:read_csr(12'h340,32'hf000f000);
      endcase
    end
    for(int a=0;a<4096;a++) begin
      @(negedge clk);addr=12'(a);valid=1;commit=0;fn=2;source_nonzero=0;
      #1;if(illegal!==!exists(12'(a))) $fatal(1,"CSR address legality %h",addr);checks++;
      if(exists(12'(a))) begin
        source_nonzero=1;source=0;#1;
        if(illegal!==(addr[11:10]==3)) $fatal(1,"CSR write intent/RO %h",addr);checks++;
      end
    end
    read_csr(12'hc01,32'h9abcdef0);read_csr(12'hc81,32'h12345678);
    write_csr(12'h300,'1);read_csr(12'h300,32'h1888);
    write_csr(12'h304,'1);read_csr(12'h304,32'h888);
    irq_s=1;irq_t=1;irq_e=1;#1;if(!irq||irq_cause!=11) $fatal(1,"IRQ priority MEI");checks++;
    irq_e=0;#1;if(!irq||irq_cause!=3) $fatal(1,"IRQ priority MSI");checks++;
    irq_s=0;#1;if(!irq||irq_cause!=7) $fatal(1,"IRQ priority MTI");checks++;
    @(negedge clk);valid=0;trap=1;trap_pc=32'h1234;trap_cause=32'h80000007;trap_tval=32'h5678;
    tick();@(negedge clk);trap=0;
    read_csr(12'h300,32'h1880);read_csr(12'h341,32'h1234);read_csr(12'h342,32'h80000007);read_csr(12'h343,32'h5678);
    if(irq) $fatal(1,"IRQ remained enabled inside trap");checks++;
    @(negedge clk);valid=0;mret=1;tick();@(negedge clk);mret=0;
    read_csr(12'h300,32'h1888);if(!irq) $fatal(1,"MRET IRQ re-evaluation");checks++;
    irq_t=0;
    write_csr(12'hb02,32'hffffffff);write_csr(12'hb82,1);
    write_csr(12'h320,1); // CY inhibited, IR enabled after this edge.
    @(negedge clk);retire=2;tick();@(negedge clk);retire=0;
    read_csr(12'hb02,1);read_csr(12'hb82,2);
    // An explicit half write replaces this edge's implicit retirement increment.
    @(negedge clk);addr=12'hb02;fn=1;source=9;valid=1;commit=1;retire=1;
    tick();@(negedge clk);commit=0;retire=0;read_csr(12'hb02,9);
    $display("V2_PASS checks=%0d",checks);$finish;
  end
  initial begin #100000;$fatal(1,"timeout");end
endmodule
