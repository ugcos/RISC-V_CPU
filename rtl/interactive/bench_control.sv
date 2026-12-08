module bench_control #(
    parameter integer LedCycles = 10000000,
    parameter logic [31:0] TimeoutCycles = 32'd3000000000
) (
    input logic clk_i, rst_i,
    input logic [4:0] press_i,
    input logic committed_i, quiet_i, trap_i, fault_i, can_start_i,
    output logic clear_o, cpu_reset_o, quiesce_o,
    output logic running_o, result_o, hdmi_mode_o, error_o,
    output logic [7:0] led_o
);
    typedef enum logic [2:0] {Idle, Run, Drain, Result, Error} state_t;
    state_t state_q;
    logic [31:0] elapsed_q;
    logic [23:0] led_count_q;
    logic [2:0] led_position_q;
    logic led_enabled_q;
    assign cpu_reset_o = state_q == Idle || clear_o;
    assign quiesce_o = state_q != Run;
    assign running_o = state_q == Run;
    assign result_o = state_q == Result;
    assign error_o = state_q == Error;
    assign led_o = led_enabled_q ? (8'b1 << led_position_q) : 8'b0;
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            state_q <= Idle;
            clear_o <= 1;
            hdmi_mode_o <= 0;
            elapsed_q <= 0;
            led_count_q <= 0;
            led_position_q <= 0;
            led_enabled_q <= 1;
        end else begin
            clear_o <= 0;
            if (press_i[3]) led_enabled_q <= !led_enabled_q;
            if (led_count_q == LedCycles - 1) begin
                led_count_q <= 0;
                if (led_enabled_q) led_position_q <= led_position_q + 1'b1;
            end else led_count_q <= led_count_q + 1'b1;
            if (press_i[0]) begin
                state_q <= Idle;
                hdmi_mode_o <= 0;
                elapsed_q <= 0;
                clear_o <= 1;
            end else case (state_q)
                Idle, Result, Error: if ((press_i[1] || press_i[2]) && (state_q == Idle || can_start_i)) begin
                    state_q <= Run;
                    clear_o <= 1;
                    hdmi_mode_o <= !press_i[1];
                    elapsed_q <= 0;
                end
                Run: begin
                    elapsed_q <= elapsed_q + 1'b1;
                    if (trap_i || fault_i || elapsed_q == TimeoutCycles) state_q <= Error;
                    else if (committed_i) state_q <= Drain;
                end
                Drain: begin
                    if (trap_i || fault_i) state_q <= Error;
                    else if (quiet_i) state_q <= Result;
                end
                default: state_q <= Error;
            endcase
        end
    end
endmodule
