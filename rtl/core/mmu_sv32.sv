// Sv32 MMU between the core's fetch unit / LSU and its native I64/D32 ports (docs/linux/MMU_DESIGN.md section 3).
// Enable=0: every port is a wire (no translation, no page faults, always idle).
// Enable=1 (timing: everything driven towards the I/D ports comes from a register here, or is a plain pass-through
// while translation is off; the TLB comparators only feed registers):
//  - Fetch: translated when satp.MODE=Sv32 and priv<M. The request is accepted into a one-entry buffer; the
//    "current page" register is checked at acceptance and the result registered, so a hit leaves for the I port
//    one cycle later. Otherwise the 4-entry ITLB is searched (next cycle) or the walker runs. A fault is answered
//    locally (error and pf on both words) once every forwarded fetch has been answered, so responses stay in order.
//  - Data: translated when satp.MODE=Sv32 and the effective privilege (MPP under MPRV in M) is below M. The LSU
//    request is accepted into a one-entry buffer; the next cycle searches the 8-entry DTLB and registers the
//    physical address and permission result; the cycle after that it leaves for the D port, or is answered locally
//    with a fault (error, pf) and never reaches the port. Translation off: pass-through.
//  - Walker: one Sv32 walk at a time through the D port. It reserves the port (w_owns_q) only while no LSU access
//    is outstanding and none leaves that cycle; the LSU then waits until the walk ends, so every D response during
//    the walk is the walker's (no owner tag). PTE reads outside [PtwBase, PtwLimit) or above 4 GiB are access faults
//    without any bus access. A/D are never written (Svade): A=0, or D=0 on a store/AMO, is a page fault. Non-leaf
//    PTEs with D/A/U set are page faults (reserved; Spike does the same).
//  - flush_i (SFENCE.VMA retirement, satp write) drops every TLB entry and the current page; buffered requests not
//    yet sent are translated again; a walk in flight finishes without filling anything.
// Permissions use the privilege/SUM/MXR of the cycle the translation is made; TLB entries hold raw PTE bits.
module mmu_sv32 #(
  parameter bit Enable = 0,
  parameter integer ItlbEntries = 4, DtlbEntries = 8,
  parameter logic [31:0] PtwBase = 32'h0, PtwLimit = 32'h0
)(
  input wire clk_i, rst_i,
  input wire [31:0] satp_i,
  input wire [1:0] priv_i, mpp_i,
  input wire mprv_i, sum_i, mxr_i,
  input wire flush_i,
  input wire fetch_flush_i,
  output wire idle_o,
  output wire d_xlate_o,
  output wire walk_req_o,               // the D port request this cycle is a page-table read
  // fetch side (virtual)
  input wire f_req_valid_i, output logic f_req_ready_o, input wire [31:0] f_req_addr_i, input wire f_req_id_i,
  output wire f_rsp_valid_o, output wire [63:0] f_rsp_data_o, output wire [1:0] f_rsp_error_o, f_rsp_pf_o,
  output wire f_rsp_id_o,
  // I port (physical)
  output logic i_req_valid_o, input wire i_req_ready_i, output logic [31:0] i_req_addr_o, output wire i_req_id_o,
  input wire i_rsp_valid_i, input wire [63:0] i_rsp_data_i, input wire [1:0] i_rsp_error_i, input wire i_rsp_id_i,
  // LSU side (virtual)
  input wire l_req_valid_i, output logic l_req_ready_o, input wire [31:0] l_req_addr_i, l_req_data_i,
  input wire l_req_write_i, input wire [3:0] l_req_mask_i, input wire [1:0] l_req_size_i, input wire [2:0] l_req_owner_i,
  input wire l_req_amo_i,
  output wire l_rsp_valid_o, input wire l_rsp_ready_i, output wire [31:0] l_rsp_data_o, output wire l_rsp_error_o,
  output wire l_rsp_pf_o, output wire [2:0] l_rsp_owner_o,
  // D port (physical)
  output logic d_req_valid_o, input wire d_req_ready_i, output logic [31:0] d_req_addr_o, d_req_data_o,
  output logic d_req_write_o, output logic [3:0] d_req_mask_o, output logic [1:0] d_req_size_o,
  output logic [2:0] d_req_owner_o,
  input wire d_rsp_valid_i, output wire d_rsp_ready_o, input wire [31:0] d_rsp_data_i, input wire d_rsp_error_i,
  input wire [2:0] d_rsp_owner_i
);
 if (!Enable) begin : gen_off
  always_comb begin
    f_req_ready_o=i_req_ready_i; i_req_valid_o=f_req_valid_i; i_req_addr_o=f_req_addr_i;
    l_req_ready_o=d_req_ready_i; d_req_valid_o=l_req_valid_i; d_req_addr_o=l_req_addr_i; d_req_data_o=l_req_data_i;
    d_req_write_o=l_req_write_i; d_req_mask_o=l_req_mask_i; d_req_size_o=l_req_size_i; d_req_owner_o=l_req_owner_i;
  end
  assign i_req_id_o=f_req_id_i;
  assign f_rsp_valid_o=i_rsp_valid_i; assign f_rsp_data_o=i_rsp_data_i; assign f_rsp_error_o=i_rsp_error_i;
  assign f_rsp_pf_o=2'b0; assign f_rsp_id_o=i_rsp_id_i;
  assign l_rsp_valid_o=d_rsp_valid_i; assign l_rsp_data_o=d_rsp_data_i; assign l_rsp_error_o=d_rsp_error_i;
  assign l_rsp_pf_o=1'b0; assign l_rsp_owner_o=d_rsp_owner_i; assign d_rsp_ready_o=l_rsp_ready_i;
  assign idle_o=1'b1; assign d_xlate_o=1'b0; assign walk_req_o=1'b0;
 end else begin : gen_on
  localparam logic [1:0] PrvU=2'd0, PrvS=2'd1, PrvM=2'd3;
  localparam logic [1:0] Ok=2'd0, PageFault=2'd1, AccessFault=2'd2;
  typedef struct packed {logic valid, mega; logic [19:0] vpn; logic [21:0] ppn; logic d, a, u, x, w, r;} entry_t;

  function automatic logic hits(entry_t e, logic [31:0] va);
    return e.valid && (e.mega ? e.vpn[19:10]==va[31:22]:e.vpn==va[31:12]);
  endfunction
  function automatic logic [31:0] phys(entry_t e, logic [31:0] va);
    return e.mega ? {e.ppn[19:10],va[21:0]}:{e.ppn[19:0],va[11:0]};
  endfunction
  // kind: 0 fetch, 1 load (LR), 2 store/AMO/SC. Returns Ok, PageFault or AccessFault (PA above 4 GiB).
  function automatic logic [1:0] check(entry_t e, logic [1:0] kind, logic [1:0] prv, logic sum, logic mxr);
    logic allowed;
    allowed = kind==0 ? e.x:(kind==1 ? (e.r || (mxr && e.x)):e.w);
    if (prv==PrvU && !e.u) allowed=0;
    if (prv==PrvS && e.u && (kind==0 || !sum)) allowed=0;
    if (!e.a || (kind==2 && !e.d)) allowed=0;
    if (!allowed) return PageFault;
    if (e.ppn[21:20]!=0) return AccessFault;
    return Ok;
  endfunction
  // PTE address of a level: PPN (34-bit physical) + VPN[i]*4; legal when below 4 GiB and inside the window.
  function automatic logic [33:0] pte_address(logic [21:0] ppn, logic [9:0] index);
    return {ppn,12'b0}+{22'b0,index,2'b0};
  endfunction
  function automatic logic window(logic [33:0] a);
    return a[33:32]==0 && a[31:0]>=PtwBase && a[31:0]<PtwLimit;
  endfunction

  wire xi=satp_i[31] && priv_i!=PrvM;
  wire [1:0] d_priv=(priv_i==PrvM && mprv_i) ? mpp_i:priv_i;
  wire xd=satp_i[31] && d_priv!=PrvM;
  assign d_xlate_o=xd;

  // Timing: every signal towards the I/D ports comes from a register of this module or is a plain pass-through
  // (translation off); the TLB comparators only feed registers.

  // ---------------- walker state
  typedef enum logic [1:0] {WIdle, WIssue, WWait, WDone} wstate_e;
  wstate_e w_state;
  logic w_for_d, w_stale, w_level, w_owns_q, w_addr_ok_q;
  logic [31:0] w_va, w_addr_q;
  logic [1:0] w_result;
  entry_t w_entry;
  logic d_out_q;                        // an LSU access is outstanding on the D port
  logic lsu_fire;                       // an LSU access leaves on the D port this cycle
  assign idle_o=w_state==WIdle;
  wire w_issue=w_state==WIssue && w_owns_q && w_addr_ok_q;
  wire w_waiting=w_state==WWait;
  assign walk_req_o=w_issue;

  // ---------------- fetch side: one accepted request buffered (ib), current page cp, ITLB
  entry_t itlb [ItlbEntries];
  entry_t cp_q;
  logic [$clog2(ItlbEntries)-1:0] itlb_rr;
  logic ib_valid, ib_id, ib_hit, ib_fault, ib_pf;      // ib_hit: ib_pa valid and executable; ib_fault: answer locally
  logic [31:0] ib_va, ib_pa;
  logic f_lr_valid, f_lr_id, f_lr_pf;
  logic [1:0] i_out_q;
  logic itlb_hit; entry_t itlb_e;
  logic start_i, start_d;
  always_comb begin
    itlb_hit=0; itlb_e='0;
    for (int n=0;n<ItlbEntries;n++) if (hits(itlb[n],ib_va)) begin itlb_hit=1; itlb_e=itlb[n]; end
  end
  wire f_take=xi && !ib_valid;                           // translated fetches enter the buffer
  wire f_local=ib_valid && ib_fault && i_out_q==0 && !f_lr_valid;
  always_comb begin
    if (ib_valid) begin
      i_req_valid_o=ib_hit; i_req_addr_o=ib_pa; f_req_ready_o=0;
    end else if (!xi) begin
      i_req_valid_o=f_req_valid_i; i_req_addr_o=f_req_addr_i; f_req_ready_o=i_req_ready_i;
    end else begin
      i_req_valid_o=0; i_req_addr_o=f_req_addr_i; f_req_ready_o=1;
    end
  end
  assign i_req_id_o=ib_valid ? ib_id:f_req_id_i;
  wire i_fire=i_req_valid_o && i_req_ready_i;
  assign f_rsp_valid_o=i_rsp_valid_i || f_lr_valid;
  assign f_rsp_data_o=f_lr_valid ? 64'b0:i_rsp_data_i;
  assign f_rsp_error_o=f_lr_valid ? 2'b11:i_rsp_error_i;
  assign f_rsp_pf_o=f_lr_valid ? {2{f_lr_pf}}:2'b0;
  assign f_rsp_id_o=f_lr_valid ? f_lr_id:i_rsp_id_i;
  wire ib_miss=ib_valid && !ib_hit && !ib_fault;

  // ---------------- data side: one accepted request buffered (db): Lookup -> Ready (or Walk)
  entry_t dtlb [DtlbEntries];
  logic [$clog2(DtlbEntries)-1:0] dtlb_rr;
  typedef enum logic [1:0] {DLookup, DWalk, DReady} dstate_e;
  dstate_e db_state;
  logic db_valid, db_write, db_amo;
  logic [31:0] db_va, db_pa, db_data;
  logic [3:0] db_mask;
  logic [1:0] db_size, db_chk;
  logic [2:0] db_owner;
  logic d_lr_valid, d_lr_pf;
  logic [2:0] d_lr_owner;
  logic dtlb_hit; entry_t dtlb_e;
  always_comb begin
    dtlb_hit=0; dtlb_e='0;
    for (int n=0;n<DtlbEntries;n++) if (hits(dtlb[n],db_va)) begin dtlb_hit=1; dtlb_e=dtlb[n]; end
  end
  wire [1:0] db_kind=(db_write || db_amo) ? 2'd2:2'd1;
  wire db_send=db_valid && db_state==DReady && db_chk==Ok && !w_owns_q;
  wire d_local=db_valid && db_state==DReady && db_chk!=Ok && !d_lr_valid && !d_out_q;
  always_comb begin
    d_req_valid_o=0; l_req_ready_o=0; lsu_fire=0;
    d_req_addr_o=l_req_addr_i; d_req_data_o=l_req_data_i; d_req_write_o=l_req_write_i;
    d_req_mask_o=l_req_mask_i; d_req_size_o=l_req_size_i; d_req_owner_o=l_req_owner_i;
    if (w_owns_q) begin
      d_req_valid_o=w_issue; d_req_addr_o=w_addr_q; d_req_data_o=0; d_req_write_o=0; d_req_mask_o=0;
      d_req_size_o=2'd2; d_req_owner_o=0;
    end else if (db_valid) begin
      d_req_valid_o=db_send; d_req_addr_o=db_pa; d_req_data_o=db_data; d_req_write_o=db_write;
      d_req_mask_o=db_mask; d_req_size_o=db_size; d_req_owner_o=db_owner;
      lsu_fire=db_send && d_req_ready_i;
    end else if (!xd) begin
      d_req_valid_o=l_req_valid_i; l_req_ready_o=d_req_ready_i;
      lsu_fire=l_req_valid_i && d_req_ready_i;
    end else begin
      l_req_ready_o=1;                                   // translated: the request enters db
    end
  end
  wire d_take=!w_owns_q && !db_valid && xd && l_req_valid_i;
  assign d_rsp_ready_o=w_waiting ? 1'b1:l_rsp_ready_i;
  assign l_rsp_valid_o=(d_rsp_valid_i && !w_waiting) || d_lr_valid;
  assign l_rsp_data_o=d_lr_valid ? 32'b0:d_rsp_data_i;
  assign l_rsp_error_o=d_lr_valid ? 1'b1:d_rsp_error_i;
  assign l_rsp_pf_o=d_lr_valid && d_lr_pf;
  assign l_rsp_owner_o=d_lr_valid ? d_lr_owner:d_rsp_owner_i;

  // walker requests: data first (the pipeline waits on it)
  always_comb begin
    start_d=w_state==WIdle && db_valid && db_state==DLookup && !dtlb_hit;
    start_i=w_state==WIdle && ib_miss && !itlb_hit && !start_d;
  end
  wire [31:0] pte=d_rsp_data_i;
  wire pte_v=pte[0], pte_r=pte[1], pte_w=pte[2], pte_x=pte[3], pte_u=pte[4], pte_a=pte[6], pte_d=pte[7];
  wire [21:0] pte_ppn=pte[31:10];
  wire [31:0] start_va=start_d ? db_va:ib_va;
  wire [33:0] root_pte=pte_address(satp_i[21:0],start_va[31:22]);
  wire [33:0] leaf_pte=pte_address(pte_ppn,w_va[21:12]);
  wire w_done_ok=w_state==WDone && !w_stale && !flush_i && w_result==Ok && w_entry.a;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      w_state<=WIdle; w_for_d<=0; w_stale<=0; w_level<=1; w_owns_q<=0; w_addr_ok_q<=0; w_va<=0; w_addr_q<=0;
      w_result<=Ok; w_entry<='0;
      for (int n=0;n<ItlbEntries;n++) itlb[n]<='0;
      for (int n=0;n<DtlbEntries;n++) dtlb[n]<='0;
      cp_q<='0; itlb_rr<=0; dtlb_rr<=0;
      ib_valid<=0; ib_id<=0; ib_hit<=0; ib_fault<=0; ib_pf<=0; ib_va<=0; ib_pa<=0;
      f_lr_valid<=0; f_lr_id<=0; f_lr_pf<=0; i_out_q<=0;
      db_state<=DLookup; db_valid<=0; db_write<=0; db_amo<=0; db_va<=0; db_pa<=0; db_data<=0; db_mask<=0;
      db_size<=0; db_chk<=Ok; db_owner<=0; d_lr_valid<=0; d_lr_pf<=0; d_lr_owner<=0; d_out_q<=0;
    end else begin
      // ---- fetch
      i_out_q<=i_out_q+2'(i_fire)-2'(i_rsp_valid_i);
      if (f_lr_valid) f_lr_valid<=0;                     // the fetch unit always accepts responses
      if (f_take && f_req_valid_i) begin
        ib_valid<=1; ib_va<=f_req_addr_i; ib_id<=f_req_id_i;
        // current page checked at acceptance; the result is registered
        ib_hit<=hits(cp_q,f_req_addr_i) && check(cp_q,2'd0,priv_i,sum_i,mxr_i)==Ok;
        ib_fault<=hits(cp_q,f_req_addr_i) && check(cp_q,2'd0,priv_i,sum_i,mxr_i)!=Ok;
        ib_pf<=check(cp_q,2'd0,priv_i,sum_i,mxr_i)==PageFault;
        ib_pa<=phys(cp_q,f_req_addr_i);
      end
      if (ib_valid && ib_hit && i_req_ready_i) ib_valid<=0;
      if (f_local) begin
        ib_valid<=0; f_lr_valid<=1; f_lr_id<=ib_id; f_lr_pf<=ib_pf;
      end
      if (ib_miss && itlb_hit) begin
        cp_q<=itlb_e;
        ib_hit<=check(itlb_e,2'd0,priv_i,sum_i,mxr_i)==Ok;
        ib_fault<=check(itlb_e,2'd0,priv_i,sum_i,mxr_i)!=Ok;
        ib_pf<=check(itlb_e,2'd0,priv_i,sum_i,mxr_i)==PageFault;
        ib_pa<=phys(itlb_e,ib_va);
      end
      // ---- data
      if (d_rsp_valid_i && d_rsp_ready_o && !w_waiting) d_out_q<=0;
      if (lsu_fire) d_out_q<=1;
      if (d_lr_valid && l_rsp_ready_i) d_lr_valid<=0;
      if (d_take) begin
        db_valid<=1; db_state<=DLookup; db_va<=l_req_addr_i; db_data<=l_req_data_i; db_write<=l_req_write_i;
        db_amo<=l_req_amo_i; db_mask<=l_req_mask_i; db_size<=l_req_size_i; db_owner<=l_req_owner_i;
      end
      if (db_valid && db_state==DLookup && dtlb_hit) begin
        db_state<=DReady; db_pa<=phys(dtlb_e,db_va); db_chk<=check(dtlb_e,db_kind,d_priv,sum_i,mxr_i);
      end
      if (start_d) db_state<=DWalk;
      if (lsu_fire && db_valid) db_valid<=0;
      if (d_local) begin
        db_valid<=0; d_lr_valid<=1; d_lr_pf<=db_chk==PageFault; d_lr_owner<=db_owner;
      end
      // ---- walker
      case (w_state)
        WIdle: if (start_d || start_i) begin
          w_for_d<=start_d; w_va<=start_va; w_level<=1; w_stale<=0; w_entry<='0; w_state<=WIssue;
          w_addr_q<=root_pte[31:0]; w_addr_ok_q<=window(root_pte);
        end
        WIssue:
          if (!w_addr_ok_q) begin w_result<=AccessFault; w_owns_q<=0; w_state<=WDone; end
          else if (!w_owns_q) begin if (!d_out_q && !lsu_fire) w_owns_q<=1; end
          else if (d_req_ready_i) w_state<=WWait;
        WWait: if (d_rsp_valid_i) begin
          if (d_rsp_error_i) begin w_result<=AccessFault; w_owns_q<=0; w_state<=WDone; end
          else if (!pte_v || (!pte_r && pte_w)) begin w_result<=PageFault; w_owns_q<=0; w_state<=WDone; end
          else if (pte_r || pte_x) begin
            w_entry<='{valid:1'b1, mega:w_level, vpn:w_va[31:12], ppn:pte_ppn,
                       d:pte_d, a:pte_a, u:pte_u, x:pte_x, w:pte_w, r:pte_r};
            w_result<=(w_level && pte_ppn[9:0]!=0) ? PageFault:Ok;
            w_owns_q<=0; w_state<=WDone;
          end else if (!w_level || pte_d || pte_a || pte_u) begin w_result<=PageFault; w_owns_q<=0; w_state<=WDone; end
          else begin
            // next level: keep the port, the address is registered for the next issue
            w_level<=0; w_addr_q<=leaf_pte[31:0]; w_addr_ok_q<=window(leaf_pte); w_state<=WIssue;
          end
        end
        WDone: begin
          w_state<=WIdle;
          if (w_done_ok) begin
            if (w_for_d) begin dtlb[dtlb_rr]<=w_entry; dtlb_rr<=dtlb_rr+1'b1; end
            else begin itlb[itlb_rr]<=w_entry; itlb_rr<=itlb_rr+1'b1; cp_q<=w_entry; end
          end
          if (w_for_d && db_valid && db_state==DWalk) begin
            if (w_stale || flush_i || w_done_ok) db_state<=DLookup;          // retranslate (hits the new entry)
            else begin db_state<=DReady; db_chk<=w_result==AccessFault ? AccessFault:PageFault; end
          end
          if (!w_for_d && ib_valid && !ib_hit && !ib_fault && !w_stale && !flush_i) begin
            if (w_done_ok) begin
              ib_hit<=check(w_entry,2'd0,priv_i,sum_i,mxr_i)==Ok;
              ib_fault<=check(w_entry,2'd0,priv_i,sum_i,mxr_i)!=Ok;
              ib_pf<=check(w_entry,2'd0,priv_i,sum_i,mxr_i)==PageFault;
              ib_pa<=phys(w_entry,ib_va);
            end else begin ib_fault<=1; ib_pf<=w_result!=AccessFault; end
          end
        end
        default: w_state<=WIdle;
      endcase
      if (flush_i) begin
        for (int n=0;n<ItlbEntries;n++) itlb[n].valid<=0;
        for (int n=0;n<DtlbEntries;n++) dtlb[n].valid<=0;
        cp_q.valid<=0;
        if (w_state!=WIdle) w_stale<=1;
        // buffered requests not yet sent are translated again
        if (ib_valid && !f_local) begin ib_hit<=0; ib_fault<=0; end
        if (db_valid && db_state==DReady && !d_local && !lsu_fire) db_state<=DLookup;
      end
      // synthesis translate_off
      if (f_lr_valid && i_rsp_valid_i) $fatal(1,"MMU local fetch fault overlaps an I response");
      if (d_lr_valid && d_rsp_valid_i && !w_waiting) $fatal(1,"MMU local data fault overlaps a D response");
      if (w_waiting && d_rsp_valid_i && d_out_q) $fatal(1,"MMU walker response while an LSU access is outstanding");
      if (w_owns_q && lsu_fire) $fatal(1,"MMU LSU access while the walker owns the D port");
      // synthesis translate_on
    end
  end
 end
endmodule
