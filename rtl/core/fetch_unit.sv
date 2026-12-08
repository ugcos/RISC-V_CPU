// Native I64 frontend, one clock. C1: no response-to-ID combinational bypass.
// Accepted reads are never cancelled: flush discards their responses and drains.
// Optional N1 RefillOnFlush accepts the registered redirect only after old IDs drain.
// Stop cancels only an unaccepted native request; an AXI adapter must hold VALID.
// Linux MMU: rsp_pf_i marks a word's error as an instruction page fault (word_pf_o); tie to 0 without an MMU.
module fetch_unit #(parameter integer Blocks=2, Outstanding=1,
    parameter bit RefillOnFlush=0,
    parameter bit UseConsumeCredit=1,
    parameter logic [31:0] BootPc=0)(
    input wire clk_i,rst_i,flush_i,stop_i,
    input wire [31:0] redirect_pc_i,
    output logic req_valid_o,
    input wire req_ready_i,
    output logic [31:0] req_addr_o,
    output logic req_id_o,
    input wire rsp_valid_i,rsp_id_i,
    output logic rsp_ready_o,
    input wire [63:0] rsp_data_i,
    input wire [1:0] rsp_error_i,consume_i,
    input wire [1:0] rsp_pf_i,
    input wire predict_taken_i,predict_slot_i,
    input wire [31:0] predict_target_i,
    output wire [31:0] predict_pc_o,
    output logic [1:0] word_valid_o,word_error_o,word_pf_o,
    output logic [31:0] word_pc_o[2],word_insn_o[2],word_next_o[2]
    ,output wire drained_o
);
    localparam integer Words=2*Blocks;
    localparam integer PointerBits=$clog2(Words),CountBits=$clog2(Words+1);
    typedef struct packed {logic [31:0] pc,insn,predicted_next; logic error,pf;} word_t;
    word_t queue_q[Words],queue_d[Words];
    logic [1:0] pending_q,pending_d,discard_q,discard_d,skip_q,skip_d;
    assign drained_o=pending_q==0;
    logic [31:0] address_q[2],address_d[2];
    logic [1:0] predicted_q,predicted_d,position_q,position_d;
    logic [31:0] target_q[2],target_d[2];
    logic [31:0] next_pc_q,next_pc_d;
    logic allocate_id_q,allocate_id_d,expected_id_q,expected_id_d;
    logic [CountBits-1:0] count_q,count_d;
    logic [PointerBits-1:0] head_q,head_d,tail_q,tail_d;
    integer used,slot,read_id,added;
    logic request_fire,response_fire,has_discard;
    wire [31:0] request_pc=(RefillOnFlush && flush_i) ? redirect_pc_i:next_pc_q;
    assign predict_pc_o=request_pc;
    initial begin
        if(!((Blocks==2 && Outstanding==1)||(Blocks==4 && (Outstanding==1||Outstanding==2))))
            $fatal(1,"unsupported fetch capacity");
        if(RefillOnFlush && Outstanding>2) $fatal(1,"flush refill supports at most N2");
        if(BootPc[1:0]!=0) $fatal(1,"BootPc alignment");
    end
    always_comb begin
        queue_d=queue_q; count_d=count_q; pending_d=pending_q;
        head_d=head_q;tail_d=tail_q;added=0;
        discard_d=discard_q; skip_d=skip_q; address_d=address_q; next_pc_d=next_pc_q;
        allocate_id_d=allocate_id_q; expected_id_d=expected_id_q;
        predicted_d=predicted_q;position_d=position_q;target_d=target_q;
        word_valid_o=0; word_error_o=0; word_pf_o=0;
        for(int n=0;n<2;n++) begin
            word_pc_o[n]=0; word_insn_o[n]=0;word_next_o[n]=0;
            if(!rst_i && !flush_i && count_q>n) begin
                word_valid_o[n]=1;
                for(int p=0;p<Words;p++) if(PointerBits'(int'(head_q)+n)==PointerBits'(p)) begin
                    word_pc_o[n]=queue_q[p].pc;word_insn_o[n]=queue_q[p].insn;
                    word_error_o[n]=queue_q[p].error;word_pf_o[n]=queue_q[p].pf;word_next_o[n]=queue_q[p].predicted_next;
                end
            end
        end
        // Responses always have their reservation, including cancelled reads.
        rsp_ready_o=!rst_i;
        response_fire=rsp_valid_i && rsp_ready_o;
        read_id=int'(rsp_id_i);
        if(!flush_i) begin
            count_d=CountBits'(int'(count_q)-int'(consume_i));
            head_d=head_q+PointerBits'(consume_i);
        end
        if(response_fire && pending_q[read_id]) begin
            pending_d[read_id]=0; discard_d[read_id]=0;
            if(Outstanding==2) expected_id_d=~expected_id_q;
            if(!flush_i && !discard_q[read_id]) begin
                if(!skip_q[read_id]) begin
                    for(int p=0;p<Words;p++) if(tail_q==PointerBits'(p)) begin
                        queue_d[p].pc=address_q[read_id];queue_d[p].insn=rsp_data_i[31:0];
                        queue_d[p].error=rsp_error_i[0];queue_d[p].pf=rsp_pf_i[0];
                        queue_d[p].predicted_next=(predicted_q[read_id] && !position_q[read_id]) ? target_q[read_id]:address_q[read_id]+4;
                    end
                    added=1;
                end
                if(!predicted_q[read_id] || position_q[read_id]) begin
                    for(int p=0;p<Words;p++) if(PointerBits'(int'(tail_q)+added)==PointerBits'(p)) begin
                        queue_d[p].pc=address_q[read_id]+4;queue_d[p].insn=rsp_data_i[63:32];
                        queue_d[p].error=rsp_error_i[1];queue_d[p].pf=rsp_pf_i[1];
                        queue_d[p].predicted_next=predicted_q[read_id] ? target_q[read_id]:address_q[read_id]+8;
                    end
                    added++;
                end
                tail_d=tail_q+PointerBits'(added);
                count_d=count_d+CountBits'(added);
            end
        end
        if(flush_i) begin
            count_d=0;head_d=0;tail_d=0;queue_d='{default:'0};next_pc_d=redirect_pc_i;
            discard_d=pending_d; // Returned old ID is already free; all others drain.
        end
        used=(RefillOnFlush && flush_i) ? 0:int'(count_q)-(UseConsumeCredit ? int'(consume_i):0);
        for(int n=0;n<2;n++) if((RefillOnFlush && flush_i) ? pending_d[n]:pending_q[n]) used+=2;
        // Ordered alternating slots keep an unaccepted request ID stable even when
        // another response frees an earlier-numbered slot under request backpressure.
        slot=Outstanding==1 ? 0:int'(allocate_id_q);
        has_discard=(RefillOnFlush && flush_i) ? |pending_d:|(discard_q & pending_q);
        req_valid_o=!rst_i && (!flush_i || RefillOnFlush) && !stop_i && !has_discard &&
            request_pc[1:0]==0 && !pending_d[slot] && used+2<=Words;
        req_addr_o={request_pc[31:3],3'b0}; req_id_o=slot==1;
        request_fire=req_valid_o && req_ready_i;
        if(request_fire) begin
            pending_d[slot]=1; discard_d[slot]=0; skip_d[slot]=request_pc[2];
            address_d[slot]=req_addr_o; next_pc_d=req_addr_o+8;
            predicted_d[slot]=predict_taken_i;position_d[slot]=predict_slot_i;target_d[slot]=predict_target_i;
            if(predict_taken_i) next_pc_d=predict_target_i;
            if(Outstanding==2) allocate_id_d=~allocate_id_q;
        end
    end
    always_ff @(posedge clk_i) begin
        if(rst_i) begin
            queue_q<='{default:'0}; count_q<=0; pending_q<=0; discard_q<=0;
            head_q<=0;tail_q<=0;
            skip_q<=0; address_q<='{default:0}; next_pc_q<=BootPc;
            allocate_id_q<=0; expected_id_q<=0;
            predicted_q<=0;position_q<=0;target_q<='{default:0};
        end else begin
            queue_q<=queue_d; count_q<=count_d; pending_q<=pending_d;
            head_q<=head_d;tail_q<=tail_d;
            discard_q<=discard_d; skip_q<=skip_d; address_q<=address_d; next_pc_q<=next_pc_d;
            allocate_id_q<=allocate_id_d; expected_id_q<=expected_id_d;
            predicted_q<=predicted_d;position_q<=position_d;target_q<=target_d;
            // synthesis translate_off
            if(!flush_i && (consume_i>2 || int'(consume_i)>count_q)) $fatal(1,"fetch over-consume");
            if(response_fire && !pending_q[read_id]) $fatal(1,"fetch unknown/duplicate response");
            if(response_fire && Outstanding==2 && rsp_id_i!=expected_id_q)
                $fatal(1,"native IF requires ordered responses");
            if(int'(count_d)>Words) $fatal(1,"fetch FIFO overflow");
            if(PointerBits'(int'(head_d)+int'(count_d))!=tail_d) $fatal(1,"fetch ring identity");
            if(int'(count_d)+2*int'(pending_d[0])+2*int'(pending_d[1])>Words)
                $fatal(1,"fetch credit invariant");
            if(flush_i && redirect_pc_i[1:0]!=0) $fatal(1,"redirect must be checked for IALIGN before IF");
            // synthesis translate_on
        end
    end
endmodule
