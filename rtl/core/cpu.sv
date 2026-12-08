module cpu #(
  parameter logic [31:0] BootPc=0,TrapEntry=32'h100,
  parameter integer FetchBlocks=4,
  parameter integer BtbEntries=16,RasDepth=0,
  parameter bit EarlyMemory=1,
  parameter bit LoadHandoff=0,
  parameter logic [31:0] NormalRamBase=0,NormalRamLimit=0,
  parameter bit DeferredOperands=1,
  parameter bit RegisteredBranchKill=1,
  parameter bit FastMultiply=1,
  parameter bit BranchAluPair=1,
  parameter bit DualIssue=1,
  parameter bit PredictionEnable=1,
 // T079: a conditional branch whose operand returns from the LSU this cycle leaves EX with
 // the captured operands and resolves in its first MEM cycle from registered values.
 parameter bit DeferLoadBranch=1,
 // T080 L1a: BTB partial tag width (0 = full block tag). 12 bits are exact for code inside any aligned 1 MiB.
 parameter integer BtbTagBits=12,
 // BTB tables in LUT-RAM (branch_predictor LutRam); 0 = unchanged.
 parameter bit BtbLutRam=0,
 // Linux: A extension (LR.W/SC.W/AMO*.W). Off: KindAmo is never decoded and all A logic is constant.
 parameter bit AtomicA=0,
 // Linux: U privilege (see csr_file). Off: M-only, original behaviour.
 parameter bit PrivU=0,
 // Linux MMU (docs/linux/MMU_DESIGN.md): S privilege, delegation, SRET and SFENCE.VMA; requires PrivU.
 // Off: M/U (or M-only), original behaviour.
 parameter bit PrivS=0,
 // Linux MMU: Sv32 translation (mmu_sv32 between fetch/LSU and the ports; requires PrivS). Off: the ports are
 // driven directly by the fetch unit and the LSU, satp stays Bare.
 parameter bit MmuSv32=0,
 // MmuSv32: physical window the page-table walker may read, [PtwBase, PtwLimit).
 parameter logic [31:0] PtwBase=0,PtwLimit=0,
 // Linux: FENCE only orders memory: it completes once every older buffered/posted write has drained
 // (d_drained_i) and no longer runs the FENCE.I cache maintenance (which invalidates the whole I-cache).
 // Off: FENCE behaves like FENCE.I's sync (original behaviour). FENCE.I is unchanged either way.
 parameter bit FenceDrainOnly=0
)(
  input wire clk_i,rst_i,quiesce_i,
  output wire quiescent_o,
  output wire i_req_valid_o,
  input wire i_req_ready_i,
  output wire [31:0] i_req_addr_o,
  output wire i_req_id_o,
  input wire i_rsp_valid_i,
  output wire i_rsp_ready_o,
  input wire [63:0] i_rsp_data_i,
  input wire [1:0] i_rsp_error_i,
  input wire i_rsp_id_i,
  output wire d_req_valid_o,
  input wire d_req_ready_i,
  output wire [31:0] d_req_addr_o,d_req_data_o,
  output wire d_req_write_o,
  output wire [3:0] d_req_mask_o,
  output wire [1:0] d_req_size_o,
  output wire [2:0] d_req_owner_o,
  input wire d_rsp_valid_i,
  output wire d_rsp_ready_o,
  input wire [31:0] d_rsp_data_i,
  input wire d_rsp_error_i,
  input wire [2:0] d_rsp_owner_i,
  output wire sync_o,
  input wire sync_i,
  // AtomicA only: memory side reports every committed write drained (cache_frontend.drained_o).
  // Unused (may stay unconnected) when AtomicA=0.
  input wire d_drained_i,
  input wire [63:0] time_i,
  input wire irq_software_i,irq_timer_i,irq_external_i,
  output cpu_types_pkg::retirement_t retire_o[2],
  output wire trap_o,
  output wire [31:0] trap_pc_o,trap_cause_o,trap_tval_o
);
 import cpu_types_pkg::*;
 typedef pipeline_slot_t slot_t;
 slot_t ex_q[2],mem_q[2],wb_q[2],ex_d[2],mem_d[2],wb_d[2];
 slot_t ex_complete[2],mem_complete[2],wb_complete[2];
 decoded_t decoded[2];
 retirement_t retire[2];
 wire [1:0] fetch_valid,fetch_error,fetch_pf;
 // fetch unit / LSU side of mmu_sv32 (identical to the ports when MmuSv32=0)
 wire f_req_valid,f_req_ready,f_req_id,f_rsp_valid,f_rsp_id;
 wire [31:0] f_req_addr;
 wire [63:0] f_rsp_data;
 wire [1:0] f_rsp_error,f_rsp_pf;
 wire l_req_valid,l_req_ready,l_req_write,l_rsp_valid,l_rsp_ready,l_rsp_error,l_rsp_pf;
 wire [31:0] l_req_addr,l_req_data,l_rsp_data;
 wire [3:0] l_req_mask;
 wire [1:0] l_req_size;
 wire [2:0] l_req_owner,l_rsp_owner;
 wire mmu_idle,d_xlate,mmu_walk_req;
 wire [31:0] fetch_pc[2],fetch_insn[2],fetch_next[2],predict_pc,predict_target;
 wire predict_taken,predict_slot;
 logic [1:0] consume,issue_count;
 wire fetch_drained;
 logic flush_fetch,stop_fetch,core_kill,branch_redirect,fence_start;
 // PrivS: SFENCE.VMA's first WB cycle refetches from pc+4 like FENCE.I, without the I-cache maintenance or
 // the predictor clear. serial_start covers both for the issue/redirect gating that FENCE.I used alone.
 logic sfence_start,serial_start;
 logic flush_q;
 // T079 deferred branch state: mem_defer_q marks an unresolved branch in MEM; mem_kill_q
 // removes the younger slots that entered MEM on the edge its redirect left MEM.
 logic [1:0] defer_ok,ex_go,mem_defer_q,mem_defer_d;
 logic mem_kill_q,mem_kill_d,mem_redirect,mem_prune;
 logic [31:0] mem_redirect_pc;
 slot_t mres[2];
 logic branch_kill_q;
 logic [31:0] flush_pc_q;
 logic [31:0] redirect_pc,boundary_q,boundary_d;
 logic [63:0] order_q,order_d;
 logic [31:0] trap_pc,trap_cause,trap_tval;
 logic trap_event,mret_event,sret_event,csr_commit;
 logic pipeline_empty,serial_live,head_serial,pair_ok,ex_move,mem_move,wb_space,ex_space;
 logic issue_fire,blocked,partial_fault;
 logic [1:0] retire_count;
 wire [31:0] rf_data[4];
 logic [4:0] rf_addr[4],write_addr[2];
 logic [31:0] write_data[2];
 logic [1:0] write_enable;
 logic [5:0] producer_valid,producer_ready,producer_fault;
 logic [5:0] live_valid;
 logic [4:0] producer_rd[6];
 logic [2:0] producer_owner[6];
 logic [31:0] producer_value[6];
 wire [3:0] source_ready,source_bound,source_ready_raw,source_bound_raw;
 wire [2:0] source_owner[4],source_owner_raw[4];
 wire [31:0] source_value[4],source_value_raw[4];
 wire [3:0] issue_source_ok=source_ready | (DeferredOperands ? source_bound:4'b0);
 logic [31:0] ex_a[2],ex_b[2];
 logic [1:0] ex_a_ready,ex_b_ready,ex_operands_ready;
 logic [31:0] ex_a_cap[2], ex_b_cap[2];
 logic [3:0] fast_ready, fast_fault;
 logic [31:0] fast_value[4];
 logic [7:0] retain;
 wire [7:0] allocated;
 wire owner_ready;
 wire [2:0] new_owner[2];
 logic [31:0] alu_a[2],alu_b[2];
 wire [31:0] alu_value[2];
 wire [1:0] alu_legal;
 logic m_valid,m_ready,m_rsp_valid,m_busy,div_block;
 logic m_kill_q;
 logic [2:0] m_kill_owner_q;
 wire [2:0] m_owner;
 wire [31:0] m_result;
 logic l_valid,l_ready,l_done,l_busy,l_fault;
 slot_t l_request;
 logic d_age_clear;
 // Platform-declared ordinary RAM only; registered sources/older success.
 wire irq_pending;
 logic handoff_old_success;
 wire [31:0] handoff_address=ex_q[0].a+ex_q[0].dec.immediate;
 // An aligned 1/2/4-byte access ends at or below a word-aligned limit iff it starts below it
 // (address+size<=limit == address<limit), so no end-address adder; the limit check is below.
 wire handoff_aligned=(ex_q[0].dec.function3[1:0]==0) ||
   (ex_q[0].dec.function3[1:0]==1 && !handoff_address[0]) ||
   (ex_q[0].dec.function3[1:0]==2 && handoff_address[1:0]==0);
 wire handoff_range=NormalRamBase<NormalRamLimit && handoff_address>=NormalRamBase &&
   handoff_address<NormalRamLimit && handoff_aligned;
 // handoff_range is a virtual-address test: off while data accesses are translated.
 wire load_handoff_ok=LoadHandoff && EarlyMemory && handoff_old_success && handoff_range && !d_xlate &&
   !l_busy && !branch_kill_q && !flush_q && !irq_pending && !quiesce_i && !serial_live &&
   ex_q[0].valid && ex_q[0].dec.kind==KindLoad && !ex_q[0].started && !ex_q[0].fault &&
   ex_q[0].a_ready && ex_q[0].b_ready &&
   (!ex_q[1].valid || ex_q[1].fault || (ex_q[1].a_ready && ex_q[1].b_ready));
 always_comb begin
   handoff_old_success=1;
   for(int n=0;n<2;n++) begin
     if(wb_q[n].valid && (!wb_q[n].done || wb_q[n].fault)) handoff_old_success=0;
     if(mem_q[n].valid && (!mem_q[n].done || mem_q[n].fault)) handoff_old_success=0;
   end
 end
 wire [2:0] l_owner;
 wire [4:0] l_cause;
 wire [31:0] l_value,l_tval,l_raw;
 // A extension. An AMO is serialized (issues alone into an empty pipeline, blocks Issue while
 // live) and executes only as the oldest WB slot: LSU read, then LSU write of the combined
 // value, with no other CPU access in between. D accesses are already in order, single
 // outstanding and never speculative, so every aq/rl ordering is satisfied without a fence.
 // amo_store_q marks the write phase of the current AMO; SC enters it directly.
 logic amo_store_q,amo_store_d,resv_valid_q;
 logic [29:0] resv_addr_q;
 wire [4:0] amo_op=wb_q[0].insn[31:27];
 wire amo_active=AtomicA && wb_q[0].valid && wb_q[0].dec.kind==KindAmo && !wb_q[0].fault;
 wire amo_is_lr=amo_op==5'b00010, amo_is_sc=amo_op==5'b00011;
 wire amo_write_phase=amo_is_sc || amo_store_q;
 wire amo_misaligned=wb_q[0].address[1:0]!=0;
 wire amo_sc_ok=resv_valid_q && resv_addr_q==wb_q[0].address[31:2];
 // Release (.rl, insn[25]): the first access of the A instruction waits until every older
 // buffered write has drained and been acknowledged (d_drained_i). The store buffer answers
 // a RAM store before it reaches memory and lets loads to other words pass it, so without
 // this wait an AMO.rl read could be performed before older stores. Non-RAM writes are
 // already blocking. No FENCE path: the I-cache is not touched.
 wire amo_order_wait=wb_q[0].insn[25] && !amo_store_q && !d_drained_i;
 // An SC that cannot write completes without any D access.
 wire amo_need_request=amo_active && !wb_q[0].started && !wb_q[0].done && !amo_order_wait &&
   !(amo_is_sc && (amo_misaligned || !amo_sc_ok));
 logic [31:0] amo_value;
 always_comb begin
   case(amo_op)
     5'b00001:amo_value=wb_q[0].b;                                             // SWAP
     5'b00100:amo_value=l_value ^ wb_q[0].b;                                   // XOR
     5'b01100:amo_value=l_value & wb_q[0].b;                                   // AND
     5'b01000:amo_value=l_value | wb_q[0].b;                                   // OR
     5'b10000:amo_value=$signed(l_value)<$signed(wb_q[0].b) ? l_value:wb_q[0].b; // MIN
     5'b10100:amo_value=$signed(l_value)<$signed(wb_q[0].b) ? wb_q[0].b:l_value; // MAX
     5'b11000:amo_value=l_value<wb_q[0].b ? l_value:wb_q[0].b;                 // MINU
     5'b11100:amo_value=l_value<wb_q[0].b ? wb_q[0].b:l_value;                 // MAXU
     default: amo_value=l_value+wb_q[0].b;                                     // ADD
   endcase
 end
 wire l_write=l_request.dec.kind==KindStore || (l_request.dec.kind==KindAmo && amo_write_phase);
 logic csr_valid;
 wire csr_illegal;
 wire [4:0] irq_cause;
 wire [31:0] csr_value,trap_vector,exception_pc,csr_mtvec,csr_stvec,csr_medeleg,csr_mideleg;
 wire [1:0] priv,csr_mpp;
 // PrivS trap entry, from CSR state only: S when delegated and taken below M; vectored mode offsets interrupts.
 function automatic logic [31:0] trap_target(input logic [31:0] cause);
   logic [31:0] base;
   base=(priv!=2'd3 && (cause[31] ? csr_mideleg[cause[4:0]]:csr_medeleg[cause[4:0]])) ? csr_stvec:csr_mtvec;
   return {base[31:2],2'b0}+(base[0] && cause[31] ? {25'b0,cause[4:0],2'b0}:32'b0);
 endfunction
 logic [31:0] csr_source;
 logic csr_source_nonzero;
 integer retired_this_edge;
 logic [31:0] branch_target;
 logic branch_taken;
 wire retire_policy_blocked,retire_policy_partial,retire_policy_trap;
 wire [31:0] retire_policy_pc,retire_policy_cause,retire_policy_tval;
 wire [31:0] retire_boundary;
 wire [63:0] retire_order;
 wire prediction_train_lane=retire[1].valid && wb_q[1].dec.kind==KindBranch;
 wire [31:0] prediction_train_pc=prediction_train_lane ? wb_q[1].pc:wb_q[0].pc;
 wire [31:0] prediction_train_next=prediction_train_lane ? wb_q[1].next_pc:wb_q[0].next_pc;
 wire [31:0] prediction_train_insn=prediction_train_lane ? wb_q[1].insn:wb_q[0].insn;
 wire branch_lane=ex_q[1].valid && ex_q[1].dec.kind==KindBranch;
 wire [31:0] branch_pc=branch_lane ? ex_q[1].pc:ex_q[0].pc;
 wire [31:0] branch_immediate=branch_lane ? ex_q[1].dec.immediate:ex_q[0].dec.immediate;
 wire [31:0] branch_a=RegisteredBranchKill ? (branch_lane ? ex_a[1]:ex_a[0]):(branch_lane ? ex_q[1].a:ex_q[0].a);
 wire [31:0] branch_b=RegisteredBranchKill ? (branch_lane ? ex_b[1]:ex_b[0]):(branch_lane ? ex_q[1].b:ex_q[0].b);
 assign retire_o=retire;
 assign trap_o=trap_event;
 assign trap_pc_o=trap_pc;
 assign trap_cause_o=trap_cause;
 assign trap_tval_o=trap_tval;
 assign quiescent_o=pipeline_empty && !m_busy && !l_busy && fetch_drained;
 // Four-block baseline permits steady K1 without a same-edge Issue -> RAM CE
 // credit path. Redirect is registered; one additional wrong-path request may
 // accept before the event reaches IF and must then drain under its own ID.
 fetch_unit #(.Blocks(FetchBlocks),.Outstanding(2),.UseConsumeCredit(0),.RefillOnFlush(1),.BootPc(BootPc)) u_fetch(
   .clk_i(clk_i),.rst_i(rst_i),.flush_i(flush_q),.redirect_pc_i(flush_pc_q),.stop_i(stop_fetch),
   .req_valid_o(f_req_valid),.req_ready_i(f_req_ready),.req_addr_o(f_req_addr),.req_id_o(f_req_id),
   .rsp_valid_i(f_rsp_valid),.rsp_ready_o(i_rsp_ready_o),.rsp_id_i(f_rsp_id),
   .rsp_data_i(f_rsp_data),.rsp_error_i(f_rsp_error),.rsp_pf_i(f_rsp_pf),.consume_i(consume),
   .predict_pc_o(predict_pc),.predict_taken_i(predict_taken),.predict_slot_i(predict_slot),.predict_target_i(predict_target),
   .word_valid_o(fetch_valid),.word_error_o(fetch_error),.word_pf_o(fetch_pf),.word_pc_o(fetch_pc),.word_insn_o(fetch_insn),
   .word_next_o(fetch_next),
   .drained_o(fetch_drained));
 branch_predictor #(.Enable(PredictionEnable),.Entries(BtbEntries),.RasDepth(RasDepth),.StrongAllocate(1),.Ways(2),.TagBits(BtbTagBits),.LutRam(BtbLutRam)) u_predictor(
   .clk_i(clk_i),.rst_i(rst_i),.clear_i(fence_start),.query_pc_i(predict_pc),
   .taken_o(predict_taken),.slot_o(predict_slot),.target_o(predict_target),
   .train_i(retire[0].valid || prediction_train_lane),.is_control_i(prediction_train_lane || wb_q[0].dec.kind==KindBranch || wb_q[0].dec.kind==KindJal || wb_q[0].dec.kind==KindJalr),
   .is_conditional_i(prediction_train_lane || wb_q[0].dec.kind==KindBranch),
   .actual_taken_i(prediction_train_next!=prediction_train_pc+4),.train_pc_i(prediction_train_pc),.actual_next_i(prediction_train_next),
   .train_insn_i(prediction_train_insn));
 for(genvar n=0;n<2;n++) begin:gen_lane
    ex_operand_capture #(.RegisteredBranchKill(RegisteredBranchKill)) u_ex_operands (
        .captured_a_i(ex_q[n].a), .captured_b_i(ex_q[n].b),
        .captured_a_ready_i(ex_q[n].a_ready), .captured_b_ready_i(ex_q[n].b_ready),
        .captured_a_owner_i(ex_q[n].a_owner), .captured_b_owner_i(ex_q[n].b_owner),
        .kind_i(ex_q[n].dec.kind), .fault_i(ex_q[n].fault),
        .producer_valid_i(producer_valid[3:0]), .producer_ready_i(producer_ready[3:0]),
        .producer_fault_i(producer_fault[3:0]), .producer_owner_i(producer_owner[0:3]),
        .producer_value_i(producer_value[0:3]),
        .a_o(ex_a_cap[n]), .b_o(ex_b_cap[n]), .a_ready_o(ex_a_ready[n]),
        .b_ready_o(ex_b_ready[n]), .operands_ready_o()
    );
    // A returning load is captured now and used for computation next cycle.
    // This view excludes combinational RAM/LSU completion from ALU/branch.
    ex_operand_capture #(.RegisteredBranchKill(RegisteredBranchKill)) u_ex_fast (
        .captured_a_i(ex_q[n].a), .captured_b_i(ex_q[n].b),
        .captured_a_ready_i(ex_q[n].a_ready), .captured_b_ready_i(ex_q[n].b_ready),
        .captured_a_owner_i(ex_q[n].a_owner), .captured_b_owner_i(ex_q[n].b_owner),
        .kind_i(ex_q[n].dec.kind), .fault_i(ex_q[n].fault),
        .producer_valid_i(producer_valid[3:0]), .producer_ready_i(fast_ready),
        .producer_fault_i(fast_fault), .producer_owner_i(producer_owner[0:3]),
        .producer_value_i(fast_value),
        .a_o(ex_a[n]), .b_o(ex_b[n]), .a_ready_o(), .b_ready_o(),
        .operands_ready_o(ex_operands_ready[n])
    );
   decoder #(.AtomicA(AtomicA),.PrivS(PrivS)) u_decoder(.instruction_i(fetch_insn[n]),.decoded_o(decoded[n]));
   alu u_alu(.op_i(ex_q[n].dec.alu_op),.a_i(alu_a[n]),.b_i(alu_b[n]),
     .result_o(alu_value[n]),.legal_o(alu_legal[n]));
 end
    issue_pairing #(.DualIssue(DualIssue), .BranchAluPair(BranchAluPair), .AluBranchPair(1)) u_pairing (
        .decoded_i(decoded), .fetch_valid_i(fetch_valid), .fetch_error_i(fetch_error),
        .fetch_pc_i(fetch_pc), .fetch_next_i(fetch_next), .source_ok_i(issue_source_ok),
        .head_serial_o(head_serial), .pair_ok_o(pair_ok), .issue_count_o(issue_count)
    );
 register_file u_rf(.clk_i(clk_i),.we_i(write_enable),.rd_addr_i(write_addr),.rd_data_i(write_data),
   .rs_addr_i(rf_addr),.rs_data_o(rf_data));
 operand_resolver u_sources(.source_addr_i(rf_addr),.rf_value_i(rf_data),
   .producer_valid_i(producer_valid),.producer_ready_i(producer_ready),.producer_fault_i(producer_fault),
   .producer_rd_i(producer_rd),.producer_owner_i(producer_owner),.producer_value_i(producer_value),
   .ready_o(source_ready_raw),.bound_o(source_bound_raw),.owner_o(source_owner_raw),.value_o(source_value_raw));
 // T076 timing: the RF/resolver read with raw rs fields; use_rs* gates the outputs afterwards.
 // An unused source then yields exactly what address x0 produced before: ready, unbound, owner 0, value 0.
 wire [3:0] source_use={decoded[1].use_rs2,decoded[1].use_rs1,decoded[0].use_rs2,decoded[0].use_rs1};
 assign source_ready=source_ready_raw | ~source_use;
 assign source_bound=source_bound_raw & source_use;
 for(genvar s=0;s<4;s++) begin : gen_source_use
   assign source_owner[s]=source_use[s] ? source_owner_raw[s]:3'b0;
   assign source_value[s]=source_use[s] ? source_value_raw[s]:32'b0;
 end
 owner_pool u_owners(.clk_i(clk_i),.rst_i(rst_i),.retain_i(retain),.request_i(issue_fire),
   .count_i(issue_count),.ready_o(owner_ready),.tag_o(new_owner),.busy_o(allocated));
 muldiv #(.FastMultiply(FastMultiply),.ResultTurnover(1)) u_m(.clk_i(clk_i),.rst_i(rst_i),.req_valid_i(m_valid),.req_ready_o(m_ready),
   .req_owner_i(ex_q[0].owner),.req_op_i(ex_q[0].dec.function3),.req_a_i(ex_q[0].a),.req_b_i(ex_q[0].b),
   .rsp_valid_o(m_rsp_valid),.rsp_ready_i(1'b1),.rsp_owner_o(m_owner),.rsp_result_o(m_result),
   .kill_valid_i(m_kill_q),.kill_owner_i(m_kill_owner_q),.busy_o(m_busy),.div_block_o(div_block));
 lsu u_lsu(.clk_i(clk_i),.rst_i(rst_i),.valid_i(l_valid),.ready_o(l_ready),
   .owner_i(l_request.owner),.write_i(l_write),
   .function_i(l_request.dec.function3),.addr_i(l_request.address),.data_i(l_request.b),
   // D launches only after every older instruction has succeeded. It always
   // drains its result; a synchronous D fault cannot cancel its own completion.
   .authorized_i(1'b1),.kill_i(1'b0),.kill_owner_i(l_owner),
   .done_o(l_done),.done_ready_i(1'b1),.done_owner_o(l_owner),.value_o(l_value),.fault_o(l_fault),
   .cause_o(l_cause),.tval_o(l_tval),.raw_value_o(l_raw),.busy_o(l_busy),
   .req_valid_o(l_req_valid),.req_ready_i(l_req_ready),.req_addr_o(l_req_addr),
   .req_write_o(l_req_write),.req_data_o(l_req_data),.req_mask_o(l_req_mask),
   .req_size_o(l_req_size),.req_owner_o(l_req_owner),.rsp_valid_i(l_rsp_valid),
   .rsp_ready_o(l_rsp_ready),.rsp_owner_i(l_rsp_owner),.rsp_data_i(l_rsp_data),.rsp_error_i(l_rsp_error),
   .rsp_pf_i(l_rsp_pf));
 wire priv_u,csr_tw,csr_tsr,csr_tvm,csr_mprv,csr_sum,csr_mxr;
 wire [31:0] sret_pc,csr_satp;
 // TLB flush: SFENCE.VMA retirement, or a satp write (which also refetches what follows it).
 wire sfence_event=PrivS && retire[0].valid && wb_q[0].dec.kind==KindSystem && wb_q[0].dec.system_op==SysSfence;
 wire satp_write_event=MmuSv32 && csr_commit && wb_q[0].dec.csr_addr==12'h180 &&
   (wb_q[0].dec.function3[1:0]==1 || csr_source_nonzero);
 mmu_sv32 #(.Enable(MmuSv32),.PtwBase(PtwBase),.PtwLimit(PtwLimit)) u_mmu(.clk_i(clk_i),.rst_i(rst_i),
   .satp_i(csr_satp),.priv_i(priv),.mpp_i(csr_mpp),.mprv_i(csr_mprv),.sum_i(csr_sum),.mxr_i(csr_mxr),
   .flush_i(sfence_event || satp_write_event),.fetch_flush_i(flush_fetch),.idle_o(mmu_idle),.d_xlate_o(d_xlate),.walk_req_o(mmu_walk_req),
   .f_req_valid_i(f_req_valid),.f_req_ready_o(f_req_ready),.f_req_addr_i(f_req_addr),.f_req_id_i(f_req_id),
   .f_rsp_valid_o(f_rsp_valid),.f_rsp_data_o(f_rsp_data),.f_rsp_error_o(f_rsp_error),.f_rsp_pf_o(f_rsp_pf),
   .f_rsp_id_o(f_rsp_id),
   .i_req_valid_o(i_req_valid_o),.i_req_ready_i(i_req_ready_i),.i_req_addr_o(i_req_addr_o),.i_req_id_o(i_req_id_o),
   .i_rsp_valid_i(i_rsp_valid_i),.i_rsp_data_i(i_rsp_data_i),.i_rsp_error_i(i_rsp_error_i),.i_rsp_id_i(i_rsp_id_i),
   .l_req_valid_i(l_req_valid),.l_req_ready_o(l_req_ready),.l_req_addr_i(l_req_addr),.l_req_data_i(l_req_data),
   .l_req_write_i(l_req_write),.l_req_mask_i(l_req_mask),.l_req_size_i(l_req_size),.l_req_owner_i(l_req_owner),
   .l_req_amo_i(l_request.dec.kind==KindAmo && !amo_is_lr),
   .l_rsp_valid_o(l_rsp_valid),.l_rsp_ready_i(l_rsp_ready),.l_rsp_data_o(l_rsp_data),.l_rsp_error_o(l_rsp_error),
   .l_rsp_pf_o(l_rsp_pf),.l_rsp_owner_o(l_rsp_owner),
   .d_req_valid_o(d_req_valid_o),.d_req_ready_i(d_req_ready_i),.d_req_addr_o(d_req_addr_o),.d_req_data_o(d_req_data_o),
   .d_req_write_o(d_req_write_o),.d_req_mask_o(d_req_mask_o),.d_req_size_o(d_req_size_o),.d_req_owner_o(d_req_owner_o),
   .d_rsp_valid_i(d_rsp_valid_i),.d_rsp_ready_o(d_rsp_ready_o),.d_rsp_data_i(d_rsp_data_i),.d_rsp_error_i(d_rsp_error_i),
   .d_rsp_owner_i(d_rsp_owner_i));
 csr_file #(.TrapEntry(TrapEntry),.AtomicA(AtomicA),.PrivU(PrivU),.PrivS(PrivS),.MmuSv32(MmuSv32)) u_csr(
   .priv_u_o(priv_u),.tw_o(csr_tw),.priv_o(priv),.tsr_o(csr_tsr),.tvm_o(csr_tvm),.sret_pc_o(sret_pc),
   .mprv_o(csr_mprv),.sum_o(csr_sum),.mxr_o(csr_mxr),.mpp_o(csr_mpp),.satp_o(csr_satp),.clk_i(clk_i),.rst_i(rst_i),.valid_i(csr_valid),
   .commit_i(csr_commit),.address_i(wb_q[0].dec.csr_addr),.function_i(wb_q[0].dec.function3),
   .source_i(csr_source),.source_nonzero_i(csr_source_nonzero),.value_o(csr_value),.illegal_o(csr_illegal),
   .retire_count_i(retire_count),.trap_i(trap_event),.trap_pc_i(trap_pc),.trap_cause_i(trap_cause),
   .trap_tval_i(trap_tval),.mret_i(mret_event),.sret_i(sret_event),.time_i(time_i),
   .irq_software_i(irq_software_i),.irq_timer_i(irq_timer_i),.irq_external_i(irq_external_i),
   .irq_o(irq_pending),.irq_cause_o(irq_cause),.trap_vector_o(trap_vector),.exception_pc_o(exception_pc),
   .mtvec_o(csr_mtvec),.stvec_o(csr_stvec),.medeleg_o(csr_medeleg),.mideleg_o(csr_mideleg));
 // M uses registered captured inputs. ALU/branch/address may use a completing
 // older result below, but the load-response -> multiplier path stays cut.
 assign m_valid=ex_q[0].valid && !branch_kill_q && ex_q[0].a_ready && ex_q[0].b_ready &&
   ex_q[0].dec.kind==KindM && !ex_q[0].started && !ex_q[0].fault && !core_kill && !(|mem_defer_q);
 // EX completion is an Owner-bound combinational helper; q/d storage remains here.
 always_comb begin
   d_age_clear=(!wb_q[0].valid || (wb_complete[0].done && !wb_complete[0].fault)) &&
     (!wb_q[1].valid || (wb_complete[1].done && !wb_complete[1].fault));
   l_request='0;
   if((wb_q[0].valid && (wb_q[0].dec.kind==KindLoad || wb_q[0].dec.kind==KindStore) && !wb_q[0].started) ||
      amo_need_request)
     l_request=wb_q[0];
   else if(d_age_clear && !mem_kill_q) begin
     if(mem_q[0].valid || mem_q[1].valid) begin
       l_request=mem_q[0];
       if(load_handoff_ok) begin
         l_request=ex_q[0];
         l_request.address=handoff_address;
       end
     end
     // LSU completion is consumed only by MEM/WB. An EX launch must move
     // the entire group on this edge, including a delayed lane-1 operand.
     else if(EarlyMemory && !branch_kill_q && ex_q[0].a_ready && ex_q[0].b_ready &&
       (!ex_q[1].valid || ex_go[1])) begin
       l_request=ex_q[0];
       // A completing older load may feed operand capture, but not another
       // RAM address/byte-enable/collision path on that same clock cycle.
       l_request.address=ex_q[0].a+ex_q[0].dec.immediate;
     end
   end
   l_valid=l_request.valid && (l_request.dec.kind==KindLoad || l_request.dec.kind==KindStore ||
     (l_request.dec.kind==KindAmo && amo_need_request)) &&
     !l_request.started && !l_request.fault && !core_kill;
 end
 assign csr_valid=wb_q[0].valid && wb_q[0].dec.kind==KindCsr && !wb_q[0].fault;
 assign csr_source=wb_q[0].dec.function3[2] ? wb_q[0].dec.immediate:wb_q[0].a;
 assign csr_source_nonzero=wb_q[0].dec.rs1!=0;
 assign csr_commit=retire[0].valid && wb_q[0].dec.kind==KindCsr;
 assign mret_event=retire[0].valid && wb_q[0].dec.kind==KindSystem && wb_q[0].dec.system_op == SysMret;
 assign sret_event=PrivS && retire[0].valid && wb_q[0].dec.kind==KindSystem && wb_q[0].dec.system_op == SysSret;
 assign sync_o=wb_q[0].valid && !wb_q[0].fault && wb_q[0].dec.kind==KindSystem &&
   ((wb_q[0].dec.system_op == SysFence && !FenceDrainOnly) || (wb_q[0].dec.system_op == SysFenceI && wb_q[0].started));
    wb_retirement u_retirement (
        .wb_i(wb_complete), .order_i(order_q), .boundary_i(boundary_q), .retire_o(retire),
        .write_enable_o(write_enable), .write_addr_o(write_addr), .write_data_o(write_data),
        .retire_count_o(retire_count), .order_o(retire_order), .boundary_o(retire_boundary),
        .blocked_o(retire_policy_blocked), .partial_fault_o(retire_policy_partial),
        .sync_trap_o(retire_policy_trap), .trap_pc_o(retire_policy_pc),
        .trap_cause_o(retire_policy_cause), .trap_tval_o(retire_policy_tval)
    );
 always_comb begin
   for(int n=0;n<2;n++) begin
     defer_ok[n]=DeferLoadBranch && ex_q[n].valid && !ex_q[n].fault && ex_q[n].dec.kind==KindBranch &&
       !ex_operands_ready[n] && ex_a_ready[n] && ex_b_ready[n];
     ex_go[n]=ex_operands_ready[n] || defer_ok[n];
   end
 end
 // MEM resolution of a deferred branch: registered operands only. The overlay feeds mem_d/wb_d;
 // producer views keep mem_complete (a branch writes no rd), so the compare never reaches Issue.
 always_comb begin
   logic taken;
   logic [31:0] target;
   taken=0;target=0;
   mres=mem_complete;mem_redirect=0;mem_prune=0;mem_redirect_pc=0;
   // A group that entered MEM in the same edge as an older MEM redirect is killed (mem_kill_q) and is cleared on
   // the next edge; while it sits in MEM it is wrong-path and must not resolve or redirect (Linux M4, 2026-10-27).
   for(int n=0;n<2;n++) if(mem_q[n].valid && mem_defer_q[n] && !mem_kill_q) begin
     target=mem_q[n].pc+mem_q[n].dec.immediate;
     case(mem_q[n].dec.function3)
       0:taken=mem_q[n].a==mem_q[n].b;
       1:taken=mem_q[n].a!=mem_q[n].b;
       4:taken=$signed(mem_q[n].a)<$signed(mem_q[n].b);
       5:taken=$signed(mem_q[n].a)>=$signed(mem_q[n].b);
       6:taken=mem_q[n].a<mem_q[n].b;
       7:taken=mem_q[n].a>=mem_q[n].b;
       default:taken=0;
     endcase
     mres[n].done=1;mres[n].result=mem_q[n].pc+4;
     mres[n].next_pc=taken ? target:mem_q[n].pc+4;
     if(taken && target[1:0]!=0) begin mres[n].fault=1;mres[n].cause=0;mres[n].tval=target;end
     // L1 is the fallthrough ALU of an L0 branch; it never survives a faulting branch or one that leaves the
     // fallthrough path. A taken branch to pc+4 keeps L1: L1 is its target (same rule as the EX path; Linux M4).
     if(n==0 && (mres[0].fault || mres[0].next_pc!=mem_q[0].pc+4) && mem_q[1].valid) begin mres[1]='0;mem_prune=1;end
     if(!mres[n].fault && mres[n].next_pc!=mem_q[n].predicted_next) begin
       mem_redirect=1;mem_redirect_pc=mres[n].next_pc;
     end
   end
 end
 always_comb begin
   ex_complete=ex_q;mem_complete=mem_q;wb_complete=wb_q;
   branch_taken=0;branch_target=branch_pc+branch_immediate;
   for(int n=0;n<2;n++) begin
     alu_a[n]=ex_q[n].dec.a_pc ? ex_q[n].pc:ex_a[n];
     alu_b[n]=ex_q[n].dec.b_imm ? ex_q[n].dec.immediate:ex_b[n];
     if(ex_q[n].valid) begin
       if(ex_a_ready[n]) begin ex_complete[n].a=ex_a_cap[n];ex_complete[n].a_ready=1;end
       if(ex_b_ready[n]) begin ex_complete[n].b=ex_b_cap[n];ex_complete[n].b_ready=1;end
     end
     if(ex_q[n].valid && !ex_q[n].fault && ex_operands_ready[n]) begin
       case(ex_q[n].dec.kind)
         KindAlu:begin ex_complete[n].result=alu_value[n];ex_complete[n].done=1;end
         KindLoad,KindStore,KindAmo:ex_complete[n].address=ex_a[n]+ex_q[n].dec.immediate;
         KindCsr,KindSystem:begin end // Effects occur only in oldest WB.
         KindM:if(n==0 && m_valid && m_ready) ex_complete[n].started=1;
         KindJal,KindJalr,KindBranch:begin
           if(ex_q[n].dec.kind==KindJalr) branch_target=(branch_a+ex_q[n].dec.immediate)&32'hfffffffe;
           if(ex_q[n].dec.kind!=KindBranch) branch_taken=1;
           else case(ex_q[n].dec.function3)
             0:branch_taken=branch_a==branch_b;
             1:branch_taken=branch_a!=branch_b;
             4:branch_taken=$signed(branch_a)<$signed(branch_b);
             5:branch_taken=$signed(branch_a)>=$signed(branch_b);
             6:branch_taken=branch_a<branch_b;
             7:branch_taken=branch_a>=branch_b;
             default:branch_taken=0;
           endcase
           ex_complete[n].done=1;ex_complete[n].result=ex_q[n].pc+4;
           ex_complete[n].next_pc=branch_taken ? branch_target:ex_q[n].pc+4;
           if(branch_taken && branch_target[1:0]!=0) begin
             ex_complete[n].fault=1;ex_complete[n].cause=0;ex_complete[n].tval=branch_target;
           end
         end
         default:begin end
       endcase
     end
     if(m_rsp_valid) begin
       if(ex_q[n].valid && ex_q[n].owner==m_owner) begin ex_complete[n].done=1;ex_complete[n].result=m_result;end
       if(mem_q[n].valid && mem_q[n].owner==m_owner) begin mem_complete[n].done=1;mem_complete[n].result=m_result;end
       if(wb_q[n].valid && wb_q[n].owner==m_owner) begin wb_complete[n].done=1;wb_complete[n].result=m_result;end
     end
     if(l_done && wb_q[n].valid && wb_q[n].owner==l_owner && wb_q[n].dec.kind!=KindAmo) begin
       wb_complete[n].done=1;wb_complete[n].result=l_value;wb_complete[n].fault=l_fault;
       wb_complete[n].cause=l_cause;wb_complete[n].tval=l_tval;
       wb_complete[n].raw_read=l_raw;
     end
     if(l_done && mem_q[n].valid && mem_q[n].owner==l_owner) begin
       mem_complete[n].done=1;mem_complete[n].result=l_value;mem_complete[n].fault=l_fault;
       mem_complete[n].cause=l_cause;mem_complete[n].tval=l_tval;mem_complete[n].raw_read=l_raw;
     end
   end
   // AMO completion (oldest WB only). Read phase: keep the old value as rd result and raw read,
   // replace b by the value to store and re-arm the request. Write phase or LR: done.
   // Faults use the store/AMO causes except for LR; nothing is written back on a fault.
   amo_store_d=amo_store_q;
   if(amo_active && amo_is_sc && !wb_q[0].started && !wb_q[0].done) begin
     if(amo_misaligned) begin
       wb_complete[0].done=1;wb_complete[0].fault=1;wb_complete[0].cause=5'd6;wb_complete[0].tval=wb_q[0].address;
     end else if(!amo_sc_ok) begin
       wb_complete[0].done=1;wb_complete[0].result=1;
     end
   end
   if(l_done && amo_active && wb_q[0].owner==l_owner) begin
     if(l_fault) begin
       wb_complete[0].done=1;wb_complete[0].fault=1;wb_complete[0].tval=l_tval;
       wb_complete[0].cause=(amo_is_lr || amo_write_phase) ? l_cause:
         (l_cause==5'd4 ? 5'd6:(l_cause==5'd13 ? 5'd15:5'd7));
     end else if(!amo_write_phase) begin
       wb_complete[0].result=l_value;wb_complete[0].raw_read=l_raw;
       if(amo_is_lr) wb_complete[0].done=1;
       else begin wb_complete[0].b=amo_value;wb_complete[0].started=0;amo_store_d=1; end
     end else begin
       wb_complete[0].done=1;
       if(amo_is_sc) wb_complete[0].result=0;
     end
   end
   if(!amo_active || core_kill || retire[0].valid) amo_store_d=0;
   if(l_valid && l_ready) begin
     if(wb_q[0].valid && wb_q[0].owner==l_request.owner) wb_complete[0].started=1;
     else if(mem_q[0].valid && mem_q[0].owner==l_request.owner) mem_complete[0].started=1;
     else if(ex_q[0].valid && ex_q[0].owner==l_request.owner) ex_complete[0].started=1;
   end
   if(csr_valid) begin
     wb_complete[0].done=1;wb_complete[0].result=csr_value;
     if(csr_illegal) begin wb_complete[0].fault=1;wb_complete[0].cause=2;wb_complete[0].tval=wb_q[0].dec.illegal_tval;end
   end
   // Serialized system completion. FENCE.I waits for real I/D visibility.
   if (wb_q[0].valid && !wb_q[0].fault && wb_q[0].dec.kind == KindSystem) begin
     case (wb_q[0].dec.system_op)
       SysEcall, SysEbreak: begin
         wb_complete[0].done = 1;
         wb_complete[0].fault = 1;
         // ECALL cause by privilege: U 8, S 9, M 11.
         wb_complete[0].cause = wb_q[0].dec.system_op == SysEcall ? (priv == 2'd0 ? 5'd8 : priv == 2'd1 ? 5'd9 : 5'd11) : 5'd3;
         // EBREAK tval: PrivS writes the breakpoint address (as Spike); otherwise 0 (both are legal).
         wb_complete[0].tval = PrivS && wb_q[0].dec.system_op == SysEbreak ? wb_q[0].pc : 0;
       end
       SysMret: begin
         wb_complete[0].done = 1;
         wb_complete[0].next_pc = exception_pc;
         if (priv != 2'd3) begin // MRET is M-only
           wb_complete[0].fault = 1;wb_complete[0].cause = 5'd2;wb_complete[0].tval = wb_q[0].dec.illegal_tval;
         end
       end
       SysSret: begin // PrivS only (decoded only then): U never, S only while TSR=0
         wb_complete[0].done = 1;
         wb_complete[0].next_pc = sret_pc;
         if (priv == 2'd0 || (priv == 2'd1 && csr_tsr)) begin
           wb_complete[0].fault = 1;wb_complete[0].cause = 5'd2;wb_complete[0].tval = wb_q[0].dec.illegal_tval;
         end
       end
       SysSfence: begin // PrivS only: U never, S only while TVM=0; then drain older writes (TLB flush in S2)
         if (priv == 2'd0 || (priv == 2'd1 && csr_tvm)) begin
           wb_complete[0].done = 1;
           wb_complete[0].fault = 1;wb_complete[0].cause = 5'd2;wb_complete[0].tval = wb_q[0].dec.illegal_tval;
         end else begin
           wb_complete[0].started = 1;
           wb_complete[0].done = wb_q[0].started && d_drained_i && mmu_idle; // TLB flush at retirement
         end
       end
       SysFence: wb_complete[0].done = FenceDrainOnly ? d_drained_i : sync_i;
       SysFenceI: begin
         wb_complete[0].started = 1;
         wb_complete[0].done = wb_q[0].started && sync_i;
       end
       SysWfi: begin
         wb_complete[0].done = 1;
         // mstatus.TW: WFI is illegal outside M; with S present, WFI in U is always illegal (Spike wfi.h).
         if ((priv != 2'd3 && csr_tw) || (PrivS && priv == 2'd0)) begin
           wb_complete[0].fault = 1;wb_complete[0].cause = 5'd2;wb_complete[0].tval = wb_q[0].dec.illegal_tval;
         end
       end
       default: begin end
     endcase
   end
 end
 // Age-ordered control: retire prefix -> trap/serial effects -> movement -> Issue.
 // Blocking assignment order in this process is part of the current contract.
 always_comb begin
   ex_d=ex_complete;mem_d=mres;wb_d=wb_complete;mem_defer_d=0;mem_kill_d=0;
   trap_event=0;trap_pc=0;trap_cause=0;trap_tval=0;
   core_kill=0;branch_redirect=0;fence_start=0;sfence_start=0;serial_start=0;flush_fetch=0;redirect_pc=boundary_q;
   boundary_d=retire_boundary;order_d=retire_order;
   blocked=retire_policy_blocked;partial_fault=retire_policy_partial;
   retired_this_edge=retire_count;
   pipeline_empty=1;serial_live=0;
   for(int n=0;n<2;n++) begin
     if(ex_q[n].valid || mem_q[n].valid || wb_q[n].valid) pipeline_empty=0;
     if((ex_q[n].valid && (ex_q[n].dec.kind==KindCsr || ex_q[n].dec.kind==KindSystem || ex_q[n].dec.kind==KindAmo)) ||
        (mem_q[n].valid && (mem_q[n].dec.kind==KindCsr || mem_q[n].dec.kind==KindSystem || mem_q[n].dec.kind==KindAmo)) ||
        (wb_q[n].valid && (wb_q[n].dec.kind==KindCsr || wb_q[n].dec.kind==KindSystem || wb_q[n].dec.kind==KindAmo))) serial_live=1;
     if(retire[n].valid) wb_d[n].valid=0;
   end
   if(retire_policy_trap) begin
     trap_event=1;trap_pc=retire_policy_pc;trap_cause=retire_policy_cause;trap_tval=retire_policy_tval;
   end
   if(pipeline_empty && !m_busy && !l_busy && irq_pending && !quiesce_i) begin
     trap_event=1;trap_pc=boundary_q;trap_cause=32'h80000000|32'(irq_cause);trap_tval=0;
   end
   if(trap_event || mret_event || sret_event) begin
     core_kill=1;flush_fetch=1;redirect_pc=trap_event ? (PrivS ? trap_target(trap_cause):trap_vector):(sret_event ? sret_pc:exception_pc);
     boundary_d=redirect_pc;ex_d='{default:slot_t'('0)};mem_d='{default:slot_t'('0)};wb_d='{default:slot_t'('0)};
   end
   fence_start=wb_q[0].valid && !wb_q[0].fault && wb_q[0].dec.kind==KindSystem &&
     wb_q[0].dec.system_op == SysFenceI && !wb_q[0].started && !core_kill;
   sfence_start=PrivS && wb_q[0].valid && !wb_q[0].fault && wb_q[0].dec.kind==KindSystem &&
     wb_q[0].dec.system_op == SysSfence && !wb_q[0].started && !core_kill &&
     !(priv == 2'd0 || (priv == 2'd1 && csr_tvm));
   serial_start=fence_start || sfence_start;
   if(serial_start) begin flush_fetch=1;redirect_pc=wb_q[0].pc+4;end
   // satp write: what was fetched after it used the old translation; refetch from pc+4.
   if(satp_write_event) begin flush_fetch=1;redirect_pc=wb_q[0].pc+4;end
   // Local movement may use capacity freed by THIS edge's retirement.
   wb_space=!wb_d[0].valid && !wb_d[1].valid && !core_kill && !partial_fault;
   mem_move=(mem_q[0].valid || mem_q[1].valid) && wb_space && !mem_kill_q;
   if(mem_move) begin wb_d=mres;mem_d='{default:slot_t'('0)};end
   if(mem_kill_q) mem_d='{default:slot_t'('0)};
   ex_space=!mem_d[0].valid && !mem_d[1].valid && !core_kill;
   ex_move=ex_q[0].valid && !branch_kill_q && ex_space && ex_go[0] &&
     (!ex_q[1].valid || ex_go[1]) &&
     (ex_q[0].dec.kind!=KindM || ex_complete[0].started || ex_complete[0].fault);
   if(ex_move) begin
     mem_d=ex_complete;ex_d='{default:slot_t'('0)};mem_defer_d=defer_ok;
     // L1 is the fallthrough ALU, never a branch delay slot. Even when the
     // predicted path matched taken, no same-group fallthrough may survive.
     if(ex_q[0].dec.kind==KindBranch &&
        (ex_complete[0].fault || ex_complete[0].next_pc!=ex_q[0].pc+4))
       mem_d[1]='0;
     // Every kind, CSR/SYSTEM included: a partial-tag BTB alias can predict any instruction taken (Linux MMU
     // 2026-10-28: csrs sstatus at 0xC01501E0 followed beq's target at 0xC00501E0). Their EX next_pc is pc+4;
     // MRET/SRET/trap/FENCE.I/SFENCE.VMA still redirect again from WB.
     for(int n=1;n>=0;n--) if(ex_q[n].valid && !ex_complete[n].fault && !defer_ok[n] &&
        ex_complete[n].next_pc!=ex_q[n].predicted_next) begin
       branch_redirect=1;flush_fetch=1;redirect_pc=ex_complete[n].next_pc;
     end
   end
   // The deferred branch is older than everything in EX: its redirect wins over an EX redirect.
   if(mem_redirect && !core_kill && !serial_start) begin
     branch_redirect=1;flush_fetch=1;redirect_pc=mem_redirect_pc;mem_kill_d=mem_move;
   end
   if(quiesce_i && pipeline_empty) begin flush_fetch=1;redirect_pc=boundary_q;end
   // Issue captures sources once; later completion follows stable Owner tags.
   stop_fetch=quiesce_i || irq_pending || serial_live;
   consume=0;issue_fire=0;
   if(!rst_i && (RegisteredBranchKill ? (!core_kill && !serial_start):!flush_fetch) &&
      !flush_q && !quiesce_i && !irq_pending && !serial_live && !div_block &&
      !(m_valid && m_ready && ex_q[0].dec.function3[2]) &&
      !ex_d[0].valid && !ex_d[1].valid && fetch_valid[0] && issue_source_ok[0] && issue_source_ok[1] &&
      (!head_serial || pipeline_empty) && owner_ready) begin
     issue_fire=1;consume=issue_count;
     // Explicit unsigned width avoids an ADS 2025.2 int-cast compare mismatch.
     for(int n=0;n<2;n++) if(n < {30'b0,issue_count}) begin
       ex_d[n]='0;ex_d[n].valid=1;ex_d[n].owner=new_owner[n];ex_d[n].dec=decoded[n];
       ex_d[n].pc=fetch_pc[n];ex_d[n].insn=fetch_insn[n];ex_d[n].next_pc=fetch_pc[n]+4;
       ex_d[n].predicted_next=fetch_next[n];
       ex_d[n].a=decoded[n].use_rs1 ? source_value[2*n]:0;
       ex_d[n].b=decoded[n].use_rs2 ? source_value[2*n+1]:0;
       ex_d[n].a_ready=!decoded[n].use_rs1 || source_ready[2*n];
       ex_d[n].b_ready=!decoded[n].use_rs2 || source_ready[2*n+1];
       ex_d[n].a_owner=source_owner[2*n];ex_d[n].b_owner=source_owner[2*n+1];
       if(decoded[n].illegal || fetch_error[n]) begin
         ex_d[n].fault=1;ex_d[n].done=1;ex_d[n].cause=fetch_error[n] ? (fetch_pf[n] ? 5'd12:5'd1):5'd2;
         ex_d[n].tval=fetch_error[n] ? fetch_pc[n]:decoded[n].illegal_tval;
       end
     end
   end
   if(branch_kill_q) ex_d='{default:slot_t'('0)};
 end
 // Only registered completion values may feed EX computation. M's output
 // is registered inside muldiv; LSU's current-cycle response is excluded.
 always_comb begin
   for(int n=0;n<2;n++) begin
     fast_ready[n]=wb_q[n].done || (m_rsp_valid && wb_q[n].valid && wb_q[n].owner==m_owner);
     fast_fault[n]=wb_q[n].fault;
     fast_value[n]=(m_rsp_valid && wb_q[n].owner==m_owner) ? m_result:wb_q[n].result;
     fast_ready[n+2]=mem_q[n].done || (m_rsp_valid && mem_q[n].valid && mem_q[n].owner==m_owner);
     fast_fault[n+2]=mem_q[n].fault;
     fast_value[n+2]=(m_rsp_valid && mem_q[n].owner==m_owner) ? m_result:mem_q[n].result;
   end
 end
 // Physical slots move; instruction identities remain stable until ALL live,
 // bound-source and accepted/draining users have released the Owner.
 always_comb begin
   retain=0;
   for(int n=0;n<2;n++) begin
     rf_addr[2*n]=decoded[n].rs1;
     rf_addr[2*n+1]=decoded[n].rs2;
     producer_valid[n]=wb_q[n].valid && wb_q[n].dec.write_rd;
     live_valid[n]=wb_q[n].valid;live_valid[n+2]=mem_q[n].valid;live_valid[n+4]=ex_q[n].valid;
     producer_valid[n+2]=mem_q[n].valid && mem_q[n].dec.write_rd;
     producer_valid[n+4]=ex_q[n].valid && ex_q[n].dec.write_rd;
     producer_ready[n]=wb_complete[n].done;producer_fault[n]=wb_complete[n].fault;
     producer_ready[n+2]=mem_complete[n].done;producer_fault[n+2]=mem_complete[n].fault;
     // With deferred binding, an EX producer is bound rather than bypassed
     // into the next Issue payload. Its registered MEM result supplies that
     // consumer next cycle. This cuts RAM -> EX ALU -> Issue in one cycle.
     producer_ready[n+4]=!DeferredOperands && ex_complete[n].done;producer_fault[n+4]=ex_complete[n].fault;
     producer_rd[n]=wb_q[n].dec.rd;producer_rd[n+2]=mem_q[n].dec.rd;producer_rd[n+4]=ex_q[n].dec.rd;
     producer_owner[n]=wb_q[n].owner;producer_owner[n+2]=mem_q[n].owner;producer_owner[n+4]=ex_q[n].owner;
     producer_value[n]=wb_complete[n].result;producer_value[n+2]=mem_complete[n].result;
     producer_value[n+4]=DeferredOperands ? 32'b0:ex_complete[n].result;
     if(wb_q[n].valid) retain[wb_q[n].owner]=1;
     if(mem_q[n].valid) retain[mem_q[n].owner]=1;
     if(ex_q[n].valid) retain[ex_q[n].owner]=1;
     if(ex_q[n].valid && !ex_q[n].a_ready) retain[ex_q[n].a_owner]=1;
     if(ex_q[n].valid && !ex_q[n].b_ready) retain[ex_q[n].b_owner]=1;
   end
   if(m_busy) retain[m_owner]=1;
   if(l_busy) retain[l_owner]=1;
 end
 always_ff @(posedge clk_i) begin
   if(rst_i) begin
     ex_q<='{default:slot_t'('0)};mem_q<='{default:slot_t'('0)};wb_q<='{default:slot_t'('0)};boundary_q<=BootPc;order_q<=0;
     flush_q<=0;flush_pc_q<=BootPc;branch_kill_q<=0;mem_defer_q<=0;mem_kill_q<=0;
     m_kill_q<=0;m_kill_owner_q<=0;
     amo_store_q<=0;resv_valid_q<=0;resv_addr_q<=0;
   end else begin
     ex_q<=ex_d;mem_q<=mem_d;wb_q<=wb_d;boundary_q<=boundary_d;order_q<=order_d;
     amo_store_q<=amo_store_d;
     // Reservation: set by a retiring LR, cleared by any SC and by every trap or MRET
     // (the kernel also clears it explicitly with an SC on each trap return).
     if(trap_event || mret_event || sret_event) resv_valid_q<=0;
     else if(retire[0].valid && wb_q[0].dec.kind==KindAmo) begin
       if(wb_q[0].insn[31:27]==5'b00010) begin resv_valid_q<=1;resv_addr_q<=wb_q[0].address[31:2]; end
       else if(wb_q[0].insn[31:27]==5'b00011) resv_valid_q<=0;
     end
     flush_q<=flush_fetch;
     mem_defer_q<=mem_defer_d;mem_kill_q<=mem_kill_d;
     branch_kill_q<=RegisteredBranchKill && branch_redirect;
     // A fault cancels younger slots on THIS edge. The unit's discard request
     // is registered, so completion -> retirement -> cancel cannot feed back
     // into completion valid. Until the unit drains, m_busy retains its Owner;
     // any intervening completion has no surviving slot and cannot write RF.
     m_kill_q<=core_kill && m_busy;
     m_kill_owner_q<=m_owner;
     // Payload is qualified only by flush_q; invalid cycles need no hold.
   flush_pc_q<=redirect_pc;
   // synthesis translate_off
     if(branch_kill_q && (ex_move || m_valid || issue_fire ||
       (l_valid && ex_q[0].valid && l_request.owner==ex_q[0].owner)))
       $fatal(1,"registered redirect allowed young execution/side effect");
     for(int n=0;n<2;n++) begin
       if(retire[n].valid && wb_complete[n].fault) $fatal(1,"fault retired");
       if(ex_q[n].valid && !allocated[ex_q[n].owner]) $fatal(1,"EX owner not allocated");
       if(mem_q[n].valid && !allocated[mem_q[n].owner]) $fatal(1,"MEM owner not allocated");
       if(wb_q[n].valid && !allocated[wb_q[n].owner]) $fatal(1,"WB owner not allocated");
       if(ex_q[n].valid && ((!ex_q[n].a_ready && !allocated[ex_q[n].a_owner]) ||
          (!ex_q[n].b_ready && !allocated[ex_q[n].b_owner]))) $fatal(1,"bound owner not allocated");
       if(ex_move && !ex_go[n] && ex_q[n].valid) $fatal(1,"unready source left EX");
       if(mem_defer_q[n] && (!mem_q[n].valid || mem_q[n].dec.kind!=KindBranch || !mem_q[n].a_ready || !mem_q[n].b_ready))
         $fatal(1,"deferred branch without captured operands");
       for(int p=0;p<2;p++) if(retire[p].valid && ex_q[n].valid) begin
         if(!ex_q[n].a_ready && ex_q[n].a_owner==wb_q[p].owner && !ex_a_ready[n])
           $fatal(1,"retiring producer lost uncaptured A source");
         if(!ex_q[n].b_ready && ex_q[n].b_owner==wb_q[p].owner && !ex_b_ready[n])
           $fatal(1,"retiring producer lost uncaptured B source");
       end
     end
     for(int a=0;a<6;a++) for(int b=a+1;b<6;b++)
       if(live_valid[a] && live_valid[b] && producer_owner[a]==producer_owner[b])
         $fatal(1,"duplicate stable owner in live producer slots");
     // LSU side of the MMU (the D port itself when MmuSv32=0; page-table reads are not instruction accesses).
     if(l_req_valid && !((wb_q[0].valid && wb_q[0].owner==l_req_owner) ||
        (d_age_clear && mem_q[0].valid && mem_q[0].owner==l_req_owner) ||
        (load_handoff_ok && ex_q[0].owner==l_req_owner) ||
        (EarlyMemory && d_age_clear && !mem_q[0].valid && !mem_q[1].valid &&
         ex_q[0].valid && ex_q[0].owner==l_req_owner)))
       $fatal(1,"side effect not authorized by oldest WB");
     if(mem_kill_q && (l_valid && !(wb_q[0].valid && wb_q[0].owner==l_request.owner)))
       $fatal(1,"wrong-path MEM request in deferred-branch kill cycle");
     if(retire[1].valid && wb_complete[0].valid && !retire[0].valid)
       $fatal(1,"young retirement bypassed oldest");
     if((ex_q[1].valid && ex_q[1].dec.kind==KindAmo) || (mem_q[1].valid && mem_q[1].dec.kind==KindAmo) ||
        (wb_q[1].valid && wb_q[1].dec.kind==KindAmo)) $fatal(1,"AMO outside lane 0");
     if(amo_active && (ex_q[0].valid || ex_q[1].valid || mem_q[0].valid || mem_q[1].valid || wb_q[1].valid))
       $fatal(1,"AMO not alone in the pipeline");
     if(!AtomicA && (wb_q[0].dec.kind==KindAmo || amo_store_q || resv_valid_q)) $fatal(1,"A logic active with AtomicA=0");
     if(AtomicA && amo_active && wb_q[0].insn[25] && $isunknown(d_drained_i)) $fatal(1,"d_drained_i must be connected when AtomicA=1");
    if(FenceDrainOnly && wb_q[0].valid && wb_q[0].dec.kind==KindSystem && wb_q[0].dec.system_op==SysFence &&
       $isunknown(d_drained_i)) $fatal(1,"d_drained_i must be connected when FenceDrainOnly=1");
     if(AtomicA && l_valid && l_ready && amo_active && wb_q[0].insn[25] && !amo_store_q && !d_drained_i)
       $fatal(1,"AMO.rl first access issued before older writes drained");
     // synthesis translate_on
   end
 end
  // synthesis translate_off
  initial if(LoadHandoff && NormalRamLimit[1:0]!=0) $fatal(1,"NormalRamLimit must be word-aligned (handoff_range)");
  // T079 simulation-only coverage of the deferred-branch path (printed as V2_T079_COVERAGE).
  longint unsigned t079_defer=0,t079_defer_l1=0,t079_mem_redirect=0,t079_mem_prune=0,t079_mem_kill=0,t079_defer_fault=0,t079_m_gated=0;
  always @(posedge clk_i) if(!rst_i) begin
    if(ex_move) for(int n=0;n<2;n++) if(defer_ok[n]) begin t079_defer++;if(n==1) t079_defer_l1++;end
    if(mem_redirect && !core_kill && !serial_start) t079_mem_redirect++;
    if(mem_prune) t079_mem_prune++;
    if(mem_kill_q && (mem_q[0].valid || mem_q[1].valid)) t079_mem_kill++;
    for(int n=0;n<2;n++) if(mem_q[n].valid && mem_defer_q[n] && mres[n].fault) t079_defer_fault++;
    if(ex_q[0].valid && !branch_kill_q && ex_q[0].a_ready && ex_q[0].b_ready && ex_q[0].dec.kind==KindM &&
       !ex_q[0].started && !ex_q[0].fault && !core_kill && (|mem_defer_q)) t079_m_gated++;
  end
  final $display("V2_T079_COVERAGE defer=%0d defer_l1=%0d mem_redirect=%0d mem_prune=%0d mem_kill=%0d defer_fault=%0d m_gated=%0d",
    t079_defer,t079_defer_l1,t079_mem_redirect,t079_mem_prune,t079_mem_kill,t079_defer_fault,t079_m_gated);
  // synthesis translate_on
endmodule
