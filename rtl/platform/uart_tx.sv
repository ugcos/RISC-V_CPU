// Ready/valid one-byte UART transmitter; no buffering beyond the active frame.
module uart_tx #(
  parameter integer ClockHz=100000000, Baud=115200
)(
  input wire clk_i,rst_i,valid_i,
  output wire ready_o,
  input wire [7:0] data_i,
  output wire tx_o
);
  localparam integer Divisor=(ClockHz+Baud/2)/Baud;
  localparam integer CounterBits=Divisor>1 ? $clog2(Divisor):1;
  logic [CounterBits-1:0] count_q;
  logic [9:0] frame_q;
  logic [3:0] remaining_q;
  initial begin
    if(ClockHz<=0 || Baud<=0 || Divisor<2) $fatal(1,"UART requires divisor >=2");
  end
  assign ready_o=!rst_i && remaining_q==0;
  assign tx_o=remaining_q==0 ? 1'b1:frame_q[0];
  always_ff @(posedge clk_i) begin
    if(rst_i) begin count_q<=0;frame_q<=10'h3ff;remaining_q<=0;end
    else if(ready_o) begin
      if(valid_i) begin
        frame_q<={1'b1,data_i,1'b0};remaining_q<=4'd10;
        count_q<=CounterBits'(Divisor-1);
      end
    end else if(count_q==0) begin
      frame_q<={1'b1,frame_q[9:1]};remaining_q<=remaining_q-1'b1;
      count_q<=CounterBits'(Divisor-1);
    end else count_q<=count_q-1'b1;
  end
endmodule
