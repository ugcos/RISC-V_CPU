// Local button requests a drained warm reset, never cancels an accepted Store.
module board_reset_ctrl (
  input wire clk_i,locked_i,key_n_i,quiescent_i,uart_idle_i,
  output wire rst_o,quiesce_o,cold_rst_o
);
  typedef enum logic [1:0] {Cold,Run,Drain,Held} state_e;
  state_e state_q;
  logic [3:0] release_q;
  logic key_meta_q,key_q;
  // Assertion is asynchronous to the CPU clock; release passes four clock
  // edges. The first button FF alone receives the asynchronous board input.
  always_ff @(posedge clk_i or negedge locked_i) begin
    if(!locked_i) begin
      release_q<=0;key_meta_q<=1;key_q<=1;state_q<=Cold;
    end else begin
      release_q<={release_q[2:0],1'b1};
      key_meta_q<=key_n_i;key_q<=key_meta_q;
      case(state_q)
        Cold: if(release_q[3]) state_q<=key_q ? Run:Held;
        Run: if(!key_q) state_q<=Drain;
        Drain: if(quiescent_i && uart_idle_i) state_q<=Held;
        Held: if(key_q) state_q<=Run;
        default: state_q<=Cold;
      endcase
    end
  end
  assign rst_o=!locked_i || !release_q[3] || state_q==Cold || state_q==Held;
  assign cold_rst_o=!locked_i || !release_q[3];
  assign quiesce_o=state_q!=Run;
endmodule
