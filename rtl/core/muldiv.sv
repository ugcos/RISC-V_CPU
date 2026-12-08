// Capacity-one M execution/holding. contracts/core.md C3.
// FastMultiply removes only the post-product copy register. Capacity stays one;
// ResultTurnover defaults off; when enabled, the released Result slot can
// accept a new Owner on the consume/discard edge. Registered source inputs stay. Physical qualification is per
// fixed build; this source alone does not establish an APM latency or Fmax.
module muldiv #(parameter bit ResultTurnover=0, parameter bit FastMultiply=1)(
    input wire clk_i, rst_i,
    input wire req_valid_i,
    output logic req_ready_o,
    input wire [2:0] req_owner_i, req_op_i,
    input wire [31:0] req_a_i, req_b_i,
    output logic rsp_valid_o,
    input wire rsp_ready_i,
    output logic [2:0] rsp_owner_o,
    output logic [31:0] rsp_result_o,
    input wire kill_valid_i,
    input wire [2:0] kill_owner_i,
    output logic busy_o, div_block_o
);
    typedef enum logic [1:0] {Idle, MulWait, DivRun, Result} state_e;
    state_e state_q;
    logic [2:0] owner_q, op_q;
    logic discard_q, negative_quotient_q, negative_remainder_q;
    logic [65:0] product_q;
    logic signed [32:0] multiply_a, multiply_b;
    logic [31:0] quotient_q, divisor_q, result_q;
    logic [32:0] remainder_q, shifted_remainder, next_remainder;
    logic [31:0] next_quotient;
    logic [5:0] remaining_q;
    logic kill_match;
    assign kill_match=kill_valid_i && kill_owner_i==owner_q && state_q!=Idle;
    assign busy_o=state_q!=Idle;
    assign div_block_o=busy_o && op_q[2];
    assign req_ready_o=!rst_i && (state_q==Idle || (ResultTurnover && state_q==Result &&
            (kill_match || discard_q || rsp_ready_i))) &&
        !(kill_valid_i && kill_owner_i==req_owner_i);
    assign rsp_valid_o=!rst_i && state_q==Result && !kill_match && !discard_q;
    assign rsp_owner_o=owner_q;
    assign rsp_result_o=FastMultiply && !op_q[2] ?
        (op_q==0 ? product_q[31:0]:product_q[63:32]):result_q;

    always_comb begin
        multiply_a=$signed({(req_op_i==1 || req_op_i==2) && req_a_i[31],req_a_i});
        multiply_b=$signed({req_op_i==1 && req_b_i[31],req_b_i});
        shifted_remainder={remainder_q[31:0],quotient_q[31]};
        next_remainder=shifted_remainder;
        next_quotient={quotient_q[30:0],1'b0};
        if(shifted_remainder>={1'b0,divisor_q}) begin
            next_remainder=shifted_remainder-{1'b0,divisor_q};
            next_quotient[0]=1'b1;
        end
    end

    always_ff @(posedge clk_i) begin
        if(rst_i) begin
            state_q<=Idle; owner_q<=0; op_q<=0; discard_q<=0;
            negative_quotient_q<=0; negative_remainder_q<=0;
            product_q<=0; quotient_q<=0; divisor_q<=0; result_q<=0;
            remainder_q<=0; remaining_q<=0;
        end else begin
            if(kill_match) discard_q<=1'b1;
            if(req_valid_i && req_ready_o) begin
                    owner_q<=req_owner_i; op_q<=req_op_i; discard_q<=0;
                    if(!req_op_i[2]) begin
                        product_q<=multiply_a*multiply_b;
                        state_q<=FastMultiply ? Result:MulWait;
                    end else if(req_b_i==0) begin
                        result_q<=req_op_i[1] ? req_a_i:32'hffffffff;
                        state_q<=Result;
                    end else begin
                        quotient_q<=!req_op_i[0] && req_a_i[31] ? -req_a_i:req_a_i;
                        divisor_q<=!req_op_i[0] && req_b_i[31] ? -req_b_i:req_b_i;
                        negative_quotient_q<=!req_op_i[0] && (req_a_i[31]^req_b_i[31]);
                        negative_remainder_q<=!req_op_i[0] && req_a_i[31];
                        remainder_q<=0; remaining_q<=6'd32; state_q<=DivRun;
                    end
            end else case(state_q)
                Idle: begin end
                MulWait: begin
                    result_q<=op_q==0 ? product_q[31:0]:product_q[63:32];
                    state_q<=discard_q || kill_match ? Idle:Result;
                end
                DivRun: begin
                    quotient_q<=next_quotient; remainder_q<=next_remainder;
                    remaining_q<=remaining_q-1'b1;
                    if(remaining_q==1) begin
                        if(op_q[1]) result_q<=negative_remainder_q ? -next_remainder[31:0]:next_remainder[31:0];
                        else result_q<=negative_quotient_q ? -next_quotient:next_quotient;
                        state_q<=discard_q || kill_match ? Idle:Result;
                    end
                end
                Result: if(kill_match || discard_q || (rsp_valid_o && rsp_ready_i)) state_q<=Idle;
                default: state_q<=Idle;
            endcase
        end
    end
endmodule
