// Tagged per-I64-block table; no ISA correctness role.
// T077 combo: RegisteredTrain applies retirement training one cycle later, cutting the
// retire -> train lookup -> table-enable path (PDS critical path, fasthit_t+SB build).
module branch_predictor #(
    parameter integer Entries=16,RasDepth=0,
    parameter integer Ways=1,
    parameter bit Enable=1,
    parameter bit StrongAllocate=0,
    parameter bit RegisteredTrain=1,
    // T080 L1a: 0 keeps the full block tag {pc[31:3],3'b0}. N>0 stores only pc[SetBits+3 +: N], the bits above
    // the set index (2-way only). Aliasing blocks share an entry; the predictor has no ISA role, so an alias
    // can only mispredict and is recovered by the normal redirect.
    parameter integer TagBits=0,
    // LutRam (docs/soc/pnr_optimization_report.md, round 2): tag/target/counter tables are not cleared by reset or
    // clear (every read of them is gated by valid_q, which still is), so they can map to LUT-RAM. 0 = unchanged.
    parameter bit LutRam=0
)(
    input wire clk_i,rst_i,clear_i,
    input wire [31:0] query_pc_i,
    output logic taken_o,slot_o,
    output logic [31:0] target_o,
    input wire train_i,is_control_i,is_conditional_i,actual_taken_i,
    input wire [31:0] train_pc_i,actual_next_i,
    input wire [31:0] train_insn_i
);
    // Training view: direct, or the retirement event registered once (dropped by clear/reset).
    logic train_r,is_control_r,is_conditional_r,actual_taken_r;
    logic [31:0] train_pc_r,actual_next_r,train_insn_r;
    if(RegisteredTrain) begin:g_train_q
        always_ff @(posedge clk_i) begin
            if(rst_i || clear_i) train_r<=0;
            else train_r<=train_i;
            is_control_r<=is_control_i;is_conditional_r<=is_conditional_i;actual_taken_r<=actual_taken_i;
            train_pc_r<=train_pc_i;actual_next_r<=actual_next_i;train_insn_r<=train_insn_i;
        end
    end else begin:g_train_d
        always_comb begin
            train_r=train_i;is_control_r=is_control_i;is_conditional_r=is_conditional_i;actual_taken_r=actual_taken_i;
            train_pc_r=train_pc_i;actual_next_r=actual_next_i;train_insn_r=train_insn_i;
        end
    end
    localparam integer IndexBits=$clog2(Entries);
    localparam integer Sets=Entries/Ways, SetBits=$clog2(Sets);
    logic [Sets-1:0] replace_q;
    logic [Entries-1:0] valid_q,position_q,conditional_q;
    logic [Entries-1:0] return_q;
    localparam integer TagWidth=TagBits==0 ? 32:TagBits;
    logic [TagWidth-1:0] tag_q[Entries] /* synthesis syn_ramstyle = "lut_ram" */;
    logic [31:0] target_q[Entries] /* synthesis syn_ramstyle = "lut_ram" */;
    function automatic [TagWidth-1:0] block_tag(input logic [31:0] pc);
        if(TagBits==0) block_tag=TagWidth'({pc[31:3],3'b0});
        else block_tag=pc[SetBits+3 +: TagWidth];
    endfunction
    logic [1:0] counter_q[Entries] /* synthesis syn_ramstyle = "lut_ram" */;
    // Both ports select from registered tags. Query never changes replacement.
    function automatic [IndexBits-1:0] lookup_index(input logic [31:0] pc);
        integer base;
        begin
            base=int'(pc[SetBits+2:3])*Ways;
            if(Ways==1) lookup_index=pc[IndexBits+2:3];
            else if(valid_q[base] && tag_q[base]==block_tag(pc)) lookup_index=IndexBits'(base);
            else if(valid_q[base+1] && tag_q[base+1]==block_tag(pc)) lookup_index=IndexBits'(base+1);
            else if(!valid_q[base]) lookup_index=IndexBits'(base);
            else if(!valid_q[base+1]) lookup_index=IndexBits'(base+1);
            else lookup_index=IndexBits'(base)+IndexBits'(replace_q[pc[SetBits+2:3]]);
        end
    endfunction
    logic [IndexBits-1:0] index_query,index_train;
    always_comb begin
        index_query=lookup_index(query_pc_i);
        index_train=lookup_index(train_pc_r);
    end
    wire same_entry=valid_q[index_train] && tag_q[index_train]==block_tag(train_pc_r) &&
        position_q[index_train]==train_pc_r[2];
    localparam integer RasWords=RasDepth==0 ? 1:RasDepth;
    localparam integer RasCountBits=$clog2(RasWords+1);
    logic [31:0] ras_q[RasWords];
    logic [RasCountBits-1:0] ras_count_q;
    wire rd_link=train_insn_r[11:7]==1 || train_insn_r[11:7]==5;
    wire rs_link=train_insn_r[19:15]==1 || train_insn_r[19:15]==5;
    wire is_jal=train_insn_r[6:0]==7'h6f;
    wire is_jalr=train_insn_r[6:0]==7'h67 && train_insn_r[14:12]==0;
    wire ras_push=(is_jal || is_jalr) && rd_link;
    wire ras_pop=is_jalr && rs_link && (!rd_link || train_insn_r[11:7]!=train_insn_r[19:15]);
    initial begin
        if(!(Ways==1||Ways==2)) $fatal(1,"unsupported BTB ways");
        if(!(Entries==16||Entries==32||Entries==64)) $fatal(1,"unsupported BTB capacity");
        if(!(RasDepth==0||RasDepth==4||RasDepth==8)) $fatal(1,"unsupported RAS capacity");
        if(TagBits!=0 && (Ways!=2 || TagBits<1 || TagBits>32-SetBits-3)) $fatal(1,"unsupported BTB tag width");
    end
    always_comb begin
        taken_o=0;slot_o=0;target_o=0;
        if(Enable && !rst_i && !clear_i && valid_q[index_query] &&
            tag_q[index_query]==block_tag(query_pc_i) &&
            (!query_pc_i[2] || position_q[index_query]) &&
            (!conditional_q[index_query] || counter_q[index_query][1])) begin
            taken_o=1;slot_o=position_q[index_query];target_o=target_q[index_query];
            if(RasDepth!=0 && return_q[index_query] && ras_count_q!=0)
                target_o=ras_q[ras_count_q-1'b1];
        end
    end
    always_ff @(posedge clk_i) begin
        if(rst_i || clear_i) begin
            replace_q<=0;
            valid_q<=0;position_q<=0;conditional_q<=0;
            return_q<=0;ras_count_q<=0;ras_q<='{default:0};
            if(!LutRam) begin tag_q<='{default:0};target_q<='{default:0};counter_q<='{default:2'b01}; end
        end else if(train_r) begin
            // Retired instructions alone update contents. Query never mutates state,
            // so wrong-path redirect needs no pointer-only "recovery" shortcut.
            if(RasDepth!=0 && is_control_r) begin
                if(ras_push) begin
                    if(ras_pop && ras_count_q!=0) ras_q[ras_count_q-1'b1]<=train_pc_r+4;
                    else if(int'(ras_count_q)<RasDepth) begin
                        ras_q[ras_count_q]<=train_pc_r+4;ras_count_q<=ras_count_q+1'b1;
                    end else begin
                        for(int n=0;n<RasWords-1;n++) ras_q[n]<=ras_q[n+1];
                        ras_q[RasWords-1]<=train_pc_r+4;
                    end
                end else if(ras_pop && ras_count_q!=0) ras_count_q<=ras_count_q-1'b1;
            end
            if(!is_control_r) begin
                if(same_entry) valid_q[index_train]<=0;
            end else begin
                // One target per block. A first not-taken branch cannot allocate a bogus
                // sequential target; later taken training allocates its actual target.
                if(actual_taken_r) begin
                    if(Ways==2) replace_q[train_pc_r[SetBits+2:3]]<=~index_train[0];
                    valid_q[index_train]<=1;tag_q[index_train]<=block_tag(train_pc_r);
                    position_q[index_train]<=train_pc_r[2];target_q[index_train]<=actual_next_r;
                    conditional_q[index_train]<=is_conditional_r;
                    return_q[index_train]<=ras_pop;
                end
                if(same_entry) begin
                    if(actual_taken_r && counter_q[index_train]!=3) counter_q[index_train]<=counter_q[index_train]+1'b1;
                    if(!actual_taken_r && counter_q[index_train]!=0) counter_q[index_train]<=counter_q[index_train]-1'b1;
                end else if(actual_taken_r) counter_q[index_train]<=StrongAllocate ? 2'b11:2'b10;
            end
        end
    end
endmodule
