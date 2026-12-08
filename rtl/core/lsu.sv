// Linux MMU: rsp_pf_i with rsp_error_i reports a page fault (load 13, store/AMO 15) instead of an access fault;
// tie to 0 without an MMU.
module lsu(
 input wire clk_i,rst_i,valid_i,write_i,authorized_i,kill_i,
 input wire [2:0] owner_i,function_i,kill_owner_i,
 input wire [31:0] addr_i,data_i,
 output wire ready_o,done_o,busy_o,fault_o,
 input wire done_ready_i,
 output wire [2:0] done_owner_o,
 output wire [31:0] value_o,tval_o,raw_value_o,
 output wire [4:0] cause_o,
 output wire req_valid_o,req_write_o,
 input wire req_ready_i,
 output wire [31:0] req_addr_o,req_data_o,
 output wire [3:0] req_mask_o,
 output wire [1:0] req_size_o,
 output wire [2:0] req_owner_o,
 input wire rsp_valid_i,rsp_error_i,
 input wire rsp_pf_i,
 output wire rsp_ready_o,
 input wire [2:0] rsp_owner_i,
 input wire [31:0] rsp_data_i
);
 typedef enum logic [1:0] {Idle,Send,WaitResponse,Holding} state_e;
 state_e state_q;
 logic write_q,discard_q,fault_q;
 logic [2:0] owner_q,function_q;
 logic [31:0] addr_q,data_q,value_q,raw_q;
 logic [4:0] cause_q;
 logic kill_match;
 wire input_misaligned=(function_i[1:0]==1 && addr_i[0]) ||
   (function_i[1:0]==2 && addr_i[1:0]!=0);
 // Experimental capacity-one turnover: consume old successful response and
 // capture next request on the same edge. Old completion uses only *_q.
 wire turnover=state_q==WaitResponse && rsp_valid_i && !rsp_error_i &&
   !discard_q && !kill_match && done_ready_i;
 wire input_payload=state_q==Idle || turnover;
 wire direct_request=input_payload && valid_i && ready_o && !input_misaligned;
 wire [2:0] bus_function=input_payload ? function_i:function_q;
 wire [31:0] bus_address=input_payload ? addr_i:addr_q;
 wire bus_write=input_payload ? write_i:write_q;
 wire incoming_done=state_q==WaitResponse && rsp_valid_i && !discard_q && !kill_match;
 logic [31:0] shifted_read;
 assign kill_match=kill_i && kill_owner_i==owner_q && state_q!=Idle;
 assign ready_o=!rst_i && (state_q==Idle || turnover) && !(kill_i && kill_owner_i==owner_i);
 assign busy_o=state_q!=Idle;
 assign done_o=!rst_i && (state_q==Holding || incoming_done) && !kill_match;
 assign done_owner_o=owner_q;
 assign value_o=incoming_done ? (write_q ? 32'b0:extend_load(rsp_data_i,function_q,addr_q[1:0])):value_q;
 assign raw_value_o=incoming_done ? rsp_data_i:raw_q;
 assign fault_o=incoming_done ? rsp_error_i:fault_q;
 assign cause_o=incoming_done ? (rsp_pf_i ? (write_q ? 5'd15:5'd13):(write_q ? 5'd7:5'd5)):cause_q;
 assign tval_o=addr_q;
 assign req_valid_o=!rst_i && (state_q==Send || direct_request) && authorized_i && !kill_match;
 assign req_addr_o=bus_address;
 assign req_data_o=(input_payload ? data_i:data_q) << {bus_address[1:0],3'b0};
 assign req_write_o=bus_write;
 assign req_mask_o=bus_write ? (bus_function[1:0]==0 ? 4'b0001:
   bus_function[1:0]==1 ? 4'b0011:4'b1111)<<bus_address[1:0]:4'b0;
 assign req_size_o=bus_function[1:0];
 assign req_owner_o=input_payload ? owner_i:owner_q;
 assign rsp_ready_o=!rst_i && state_q==WaitResponse;
 assign shifted_read=rsp_data_i >> {addr_q[1:0],3'b0};
 function automatic [31:0] extend_load(input [31:0] raw,input [2:0] fn,input [1:0] offset);
   logic [31:0] shifted;
   shifted=raw>>{offset,3'b0};
   case(fn)
     0:return {{24{shifted[7]}},shifted[7:0]};
     1:return {{16{shifted[15]}},shifted[15:0]};
     2:return shifted;
     4:return {24'b0,shifted[7:0]};
     5:return {16'b0,shifted[15:0]};
     default:return 0;
   endcase
 endfunction
 always_ff @(posedge clk_i) begin
   if(rst_i) begin
     state_q<=Idle;write_q<=0;discard_q<=0;fault_q<=0;owner_q<=0;
     function_q<=0;addr_q<=0;data_q<=0;value_q<=0;cause_q<=0;raw_q<=0;
   end else begin
     case(state_q)
       Idle:if(valid_i && ready_o) begin
         owner_q<=owner_i;function_q<=function_i;addr_q<=addr_i;
         data_q<=data_i;write_q<=write_i;discard_q<=0;fault_q<=0;value_q<=0;
         if(input_misaligned) begin
           fault_q<=1;cause_q<=write_i ? 5'd6:5'd4;state_q<=Holding;
         end else state_q<=req_valid_o && req_ready_i ? WaitResponse:Send;
       end
       Send:begin
         if(kill_match) state_q<=Idle;
         else if(req_valid_o && req_ready_i) state_q<=WaitResponse;
       end
       WaitResponse:begin
         if(kill_match) discard_q<=1;
         if(rsp_valid_i && rsp_ready_o) begin
           raw_q<=rsp_data_i;
           if(discard_q || kill_match) state_q<=Idle;
           else begin
             state_q<=done_ready_i ? Idle:Holding;fault_q<=rsp_error_i;
             cause_q<=rsp_pf_i ? (write_q ? 5'd15:5'd13):(write_q ? 5'd7:5'd5);
             if(write_q) value_q<=0;
             else case(function_q)
               0:value_q<={{24{shifted_read[7]}},shifted_read[7:0]};
               1:value_q<={{16{shifted_read[15]}},shifted_read[15:0]};
               2:value_q<=shifted_read;
               4:value_q<={24'b0,shifted_read[7:0]};
               5:value_q<={16'b0,shifted_read[15:0]};
               default:value_q<=0;
             endcase
           end
         end
       end
       Holding:if(kill_match || (done_o && done_ready_i)) state_q<=Idle;
       default:state_q<=Idle;
     endcase
     if(turnover && valid_i && ready_o) begin
       owner_q<=owner_i;function_q<=function_i;addr_q<=addr_i;
       data_q<=data_i;write_q<=write_i;discard_q<=0;fault_q<=0;value_q<=0;
       if(input_misaligned) begin
         fault_q<=1;cause_q<=write_i ? 5'd6:5'd4;state_q<=Holding;
       end else state_q<=req_valid_o && req_ready_i ? WaitResponse:Send;
     end
     // synthesis translate_off
     if(rsp_valid_i && rsp_ready_o && rsp_owner_i!=owner_q) $fatal(1,"LSU response owner mismatch");
     if(kill_match && write_q && state_q==WaitResponse)
       $fatal(1,"accepted store cannot be younger than a killing event");
     if(valid_i && ready_o && (function_i[1:0]>2 || (write_i && function_i>2)))
       $fatal(1,"illegal LSU function reached execution");
     // synthesis translate_on
   end
 end
endmodule
