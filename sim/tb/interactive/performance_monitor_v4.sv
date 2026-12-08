`timescale 1ns/1ps
// V4 (T077): V3 + memory-side store buffer awareness. DCache requests issued by the store buffer
// (drains) are classified separately and never update CPU-request (Owner-indexed) DCache state.
// V3 (T076): V2 + T076-M + Load-use execute-acceptance chain + exclusive D wait cause.
// V2: Extended attribution - Load-use chain, Store phases, DCache hit gaps, backend disambiguation
// Simulation-only passive observer. No ports, force/deposit, clock or DUT writes.
`define C tb_perf_case.test.dut.u_cpu
`define T tb_perf_case.test.dut
`define F tb_perf_case.test.dut.u_cpu.u_fetch
module performance_monitor #(parameter bit CacheEnable=1, IBypass=0, DBypass=0, StoreBuffer=0);
    import cpu_types_pkg::*;
    longint unsigned counters[string];
    longint unsigned histograms[string];
    longint unsigned wait_start[string];
    bit wait_live[string];
    longint unsigned cycle=0;
    bit alive[8]='{default:0}, born_window[8], computed[8], ready_seen[8];
    longint unsigned born[8], ready_cycle[8], response_cycle[8], dep_response[8][2];
    int issue_lane[8], kind[8], dep_owner[8][2];
    bit load_dep[8][2], dep_done[8][2];
    logic [31:0] saved_pc[8], saved_insn[8];

    // V2: EX acceptance tracking for Load-use chain analysis
    bit ex_accepted[8]='{default:0}; // Flag: instruction accepted to EX this cycle
    longint unsigned ex_accept_cycle[8]; // Cycle when instruction first accepted to EX

    // V2: Store lifecycle tracking (non-overlapping phases)
    bit store_in_lsu[8]='{default:0}; // Store accepted by LSU, not yet sent to DCache
    bit store_in_dcache[8]='{default:0}; // Store sent to DCache, waiting for completion

    bit i_live[2]='{default:0},i_win[2],i_seen[2],i_hit[2],i_classified[2];
    longint unsigned i_start[2],i_last=0;
    bit i_last_win=0;
    bit d_live[8]='{default:0},d_win[8],d_seen[8],d_store[8],d_hit[8],d_classified[8];
    longint unsigned d_start[8],d_last=0;
    bit d_last_win=0;

    // V2: DCache consecutive hit gap tracking
    longint unsigned previous_d_accept=0, previous_d_accept_hit=0;
    bit previous_d_hit=0, previous_d_window=0;

    bit m_live=0,m_win=0;
    longint unsigned m_start=0;
    int m_op=0;
    bit recovery=0,recovery_win=0,previous_win=0;
    longint unsigned recovery_start=0;
    int trace,metrics,trace_count=0;
    bit win;
    int ni,nr,id,k,p,chosen,tag;
    bit [7:0] pre_live,post_live,retired_mask,accepted_mask;
    bit raw_hazard,waw_hazard,dual_mem,type_ok,path_ok,legal_ok,expected_pair;
    bit control_block,serial_block,div_block,occupied,operand_block,downstream,source_block,backend_available;
    string primary,zero_retire,why,stage,source_kind;
    // T076-M passive counters
    // V3: Load-use chain bookkeeping (per consumer Owner) and per-Load D timestamps
    bit lu_live[8]='{default:0}, lu_win[8], lu_dep[8][2];
    int lu_lane[8], lu_kind[8], lu_prod[8][2];
    longint unsigned lu_issue[8], ld_acc[8]='{default:0}, ld_rsp[8]='{default:0};
    longint unsigned c_a,c_rs,c_rd,c_m;
    int c_p;
    bit w_wb,w_mem,w_ex,w_any;
    string w_cause;
    bit m_a1,m_a2,m_a,m_stall,m_b,m_other,m_bdc,m_bpre,m_bpost,m_bsole;
    int m_bown;
    string m_cls;
    bit lu_returned[8]='{default:0};
    longint unsigned lu_pend_any[8]='{default:0}, lu_pend_sole[8]='{default:0};

    task automatic add(input string name,input longint unsigned amount=1);
        if(!counters.exists(name))counters[name]=0;
        counters[name]+=amount;
    endtask
    task automatic hist(input string name,input longint unsigned latency);
        string key;
        if(latency>1000000)$fatal(1,"MONITOR implausible latency %s %0d",name,latency);
        key=$sformatf("%s %0d",name,latency);
        if(!histograms.exists(key))histograms[key]=0;
        histograms[key]++;
    endtask
    task automatic episode(input string name,input bit condition);
        if(!wait_live.exists(name))wait_live[name]=0;
        if(win && condition)begin
            if(!wait_live[name])begin wait_live[name]=1;wait_start[name]=cycle;end
        end else if(wait_live[name])begin
            if(win)hist({name,"_episode"},cycle-wait_start[name]);
            else add({name,"_episode_right_censored"});
            wait_live[name]=0;
        end
    endtask
    task automatic event_trace(input string reason,input int owner);
        if(trace_count<64)begin
            $fdisplay(trace,"cycle=%0d window=%0d reason=%s owner=%0d pc=%08h insn=%08h",cycle,win,reason,owner,saved_pc[owner],saved_insn[owner]);
            trace_count++;
        end
    endtask
    function automatic string kind_name(input int value);
        case(value)
            0:return "alu";1:return "branch";2:return "jal";3:return "jalr";
            4:return "load";5:return "store";6:return "muldiv";7:return "csr";8:return "system";
            default:return "unknown";
        endcase
    endfunction
    task automatic check_identity(input int owner,input logic[31:0] pc,insn);
        if(!alive[owner] || saved_pc[owner]!==pc || saved_insn[owner]!==insn)
            $fatal(1,"MONITOR stable Owner identity mismatch owner=%0d pc=%h",owner,pc);
    endtask
    initial begin
        trace=$fopen("events.log","w");
        $fdisplay(trace,"bounded trace, at most 64 examples; not a cycle-by-cycle waveform");
        $fdisplay(trace,"Monitor V2: Load-use chain, Store phases, DCache hit gaps, backend disambiguation");
    end

    always @(posedge `T.clk) begin
        if(!`T.rst)begin
            cycle++;
            win=`T.measuring;
            pre_live=0;post_live=0;retired_mask=0;accepted_mask=0;
            ni=0;nr=0;
            for(int n=0;n<2;n++)begin
                if(`C.ex_q[n].valid)begin pre_live[`C.ex_q[n].owner]=1;check_identity(`C.ex_q[n].owner,`C.ex_q[n].pc,`C.ex_q[n].insn);end
                if(`C.mem_q[n].valid)begin pre_live[`C.mem_q[n].owner]=1;check_identity(`C.mem_q[n].owner,`C.mem_q[n].pc,`C.mem_q[n].insn);end
                if(`C.wb_q[n].valid)begin pre_live[`C.wb_q[n].owner]=1;check_identity(`C.wb_q[n].owner,`C.wb_q[n].pc,`C.wb_q[n].insn);end
                if(`C.ex_d[n].valid)post_live[`C.ex_d[n].owner]=1;
                if(`C.mem_d[n].valid)post_live[`C.mem_d[n].owner]=1;
                if(`C.wb_d[n].valid)post_live[`C.wb_d[n].owner]=1;
                if(`C.issue_fire && n<int'(`C.issue_count) && `C.ex_d[n].valid &&
                    `C.ex_d[n].owner==`C.new_owner[n] && `C.ex_d[n].pc==`C.fetch_pc[n] && `C.ex_d[n].insn==`C.fetch_insn[n])begin
                    accepted_mask[`C.new_owner[n]]=1;ni++;
                    // V2: Track EX acceptance for Load-use analysis
                    if(!ex_accepted[`C.new_owner[n]])begin
                        ex_accepted[`C.new_owner[n]]=1;
                        ex_accept_cycle[`C.new_owner[n]]=cycle;
                    end
                end
                if(`T.retired[n].valid)nr++;
            end
            if(`C.issue_fire && ni!=int'(`C.issue_count))$fatal(1,"MONITOR issue intent was not captured");
            if(nr!=int'(`C.retire_count))$fatal(1,"MONITOR retirement event mismatch");

            // T076-M: LSU throughput / Load-use attribution. Uses pre-edge DUT values and
            // pre-edge monitor state (d_live = accepted before this edge, not yet consumed).
            // Every counter below increments at most once per window cycle.
            if(win)begin
                m_a1=`C.l_valid && !`C.l_ready;
                m_a2=!`C.l_valid && `C.l_busy && (
                    (`C.wb_q[0].valid && (`C.wb_q[0].dec.kind inside {KindLoad,KindStore}) && !`C.wb_q[0].started && !`C.wb_q[0].fault) ||
                    (`C.mem_q[0].valid && (`C.mem_q[0].dec.kind inside {KindLoad,KindStore}) && !`C.mem_q[0].started && !`C.mem_q[0].fault) ||
                    (`C.ex_q[0].valid && (`C.ex_q[0].dec.kind inside {KindLoad,KindStore}) && !`C.ex_q[0].started && !`C.ex_q[0].fault &&
                     `C.ex_q[0].a_ready && `C.ex_q[0].b_ready && !`C.branch_kill_q));
                m_a=m_a1 || m_a2;
                m_stall=`C.ex_q[0].valid && !`C.ex_move;
                m_b=0;m_other=0;m_bdc=0;m_bpre=0;m_bpost=0;m_bown=-1;
                if(m_stall)for(int n=0;n<2;n++)if(`C.ex_q[n].valid && !`C.ex_operands_ready[n])begin
                    if(`C.ex_a_ready[n] && `C.ex_b_ready[n])m_other=1;
                    for(int s=0;s<2;s++)if(s==0 ? !`C.ex_a_ready[n] : !`C.ex_b_ready[n])begin
                        id=s==0 ? int'(`C.ex_q[n].a_owner) : int'(`C.ex_q[n].b_owner);
                        if(alive[id] && kind[id]==4)begin
                            m_b=1;
                            if(d_live[id])begin m_bdc=1;m_bown=id;end
                            else if(lu_returned[id])m_bpost=1;
                            else m_bpre=1;
                        end else m_other=1;
                    end
                end
                // Sole: EX would have moved this edge if every Load-owned operand were ready.
                m_bsole=m_b && !m_other && `C.ex_space && !`C.branch_kill_q &&
                    (`C.ex_q[0].dec.kind!=KindM || `C.ex_complete[0].started || `C.ex_complete[0].fault);
                m_cls=m_bdc ? "dcache" : m_bpre ? (`C.l_busy ? "prelaunch_lsu_busy" : "prelaunch_lsu_idle") : "postreturn";
                add("t076m_window_cycles");
                if(m_stall)add("t076m_ex_stall_cycles");
                if(m_a1)add("t076m_A1_req_valid_not_ready");
                if(m_a2)add("t076m_A2_age_gate_next_mem_ready");
                if(m_a)begin
                    add("t076m_A_cycles");
                    add(`C.u_lsu.write_q ? "t076m_A_inflight_store" : "t076m_A_inflight_load");
                    add($sformatf("t076m_A_lsu_state_%0d",int'(`C.u_lsu.state_q)));
                    add($sformatf("t076m_A_dcache_state_%0d",int'(tb_perf_case.test.dut.u_cache.u_native.gen_cache.u_dcache.state_q)));
                    if(m_stall)add("t076m_A_and_ex_stall");
                    if(ni==0)add("t076m_A_and_issue_zero");
                end
                if(m_b)begin add("t076m_B_any_cycles");add({"t076m_B_any_",m_cls});end
                if(m_bsole)begin add("t076m_B_sole_cycles");add({"t076m_B_sole_",m_cls});end
                if(m_bdc)begin lu_pend_any[m_bown]++;if(m_bsole)lu_pend_sole[m_bown]++;end
                if(m_a && m_b)add("t076m_AB_any_overlap");
                if(m_a && !m_b)add("t076m_A_only_vs_B_any");
                if(!m_a && m_b)add("t076m_B_any_only");
                if(m_a || m_b)add("t076m_A_or_B_any_union");
                if(m_a && m_bsole)add("t076m_AB_sole_overlap");
                if(m_a || m_bsole)add("t076m_A_or_B_sole_union");
                if(m_other && m_b)add("t076m_B_with_nonload_operand_or_unattributed");
                // V3: exactly one cause per cycle in which a launch-ready, unstarted access exists.
                w_wb=`C.wb_q[0].valid && (`C.wb_q[0].dec.kind inside {KindLoad,KindStore}) && !`C.wb_q[0].started && !`C.wb_q[0].fault;
                w_mem=`C.mem_q[0].valid && (`C.mem_q[0].dec.kind inside {KindLoad,KindStore}) && !`C.mem_q[0].started && !`C.mem_q[0].fault;
                w_ex=`C.ex_q[0].valid && (`C.ex_q[0].dec.kind inside {KindLoad,KindStore}) && !`C.ex_q[0].started && !`C.ex_q[0].fault &&
                    `C.ex_q[0].a_ready && `C.ex_q[0].b_ready;
                w_any=w_wb || w_mem || w_ex;
                if(w_any)begin
                    if(`C.l_valid && `C.l_ready && (!`C.d_req_valid_o || `C.d_req_ready_i))w_cause="accepted";
                    else if(`C.l_valid && !`C.l_ready)w_cause="lsu_capacity";
                    else if(`C.l_valid && `C.l_ready)w_cause="dcache_backpressure";
                    else if(`C.l_busy)w_cause="age_gate_lsu_busy";
                    else if(!`C.d_age_clear)w_cause="age_gate_older_unfinished";
                    else if(!w_wb && !w_mem)w_cause="ex_launch_condition";
                    else w_cause="unclassified";
                    add({"t076v3_dwait_",w_cause});
                    add("t076v3_dwait_cycles");
                end
            end
            if(`C.d_req_valid_o && `C.d_req_ready_i && !`C.d_req_write_o)ld_acc[int'(`C.d_req_owner_o)]=cycle;
            if(`C.d_rsp_valid_i && `C.d_rsp_ready_o)ld_rsp[int'(`C.d_rsp_owner_i)]=cycle;
            // Deferred hit/miss attribution of in-DCache Load-use cycles at response consumption.
            if(`C.d_rsp_valid_i && `C.d_rsp_ready_o)begin
                id=int'(`C.d_rsp_owner_i);
                if(alive[id] && kind[id]==4)begin
                    lu_returned[id]=1;
                    m_cls=!d_classified[id] ? "uncached" : d_hit[id] ? "hit" : "miss";
                    if(lu_pend_any[id])add({"t076m_B_any_dcache_",m_cls},lu_pend_any[id]);
                    if(lu_pend_sole[id])add({"t076m_B_sole_dcache_",m_cls},lu_pend_sole[id]);
                    if(d_win[id])add({"t076m_load_response_",m_cls});
                end
                lu_pend_any[id]=0;lu_pend_sole[id]=0;
            end

            // V2: Issue-to-EX-accept latency tracking
            for(int n=0;n<2;n++)if(accepted_mask[n] && alive[n])begin
                if(born_window[n])begin
                    hist("issue_to_ex_accept_latency",cycle-born[n]);
                    if((load_dep[n][0] || load_dep[n][1]))begin
                        hist("load_use_issue_to_ex_accept",cycle-born[n]);
                        if(cycle==born[n])add("load_use_accepted_immediately");
                        else add("load_use_delayed_ex_accept");
                    end
                    if(cycle==born[n])add("instruction_accepted_same_cycle_as_issue");
                end
            end

            if(win && !previous_win)begin
                for(int t=0;t<8;t++)if(alive[t])add("live_at_window_start");
            end
            if(!win && previous_win)begin
                for(int t=0;t<8;t++)if(alive[t])add("live_at_window_end");
            end
            previous_win=win;
            episode("lsu_busy",`C.l_busy);
            episode("wb_head_unfinished",`C.wb_q[0].valid && !`C.wb_complete[0].done);
            episode("ex_operand_wait",(`C.ex_q[0].valid && !`C.ex_operands_ready[0]) || (`C.ex_q[1].valid && !`C.ex_operands_ready[1]));
            episode("ex_downstream_block",`C.ex_q[0].valid && !`C.ex_space);
            episode("owner_shortage",!`C.owner_ready);
            episode("store_response_wait",`C.u_lsu.state_q==2 && `C.u_lsu.write_q);

            // Observe completed transactions before a same-edge replacement request.
            if(`C.i_rsp_valid_i)begin
                id=int'(`C.i_rsp_id_i);
                if(!i_live[id])$fatal(1,"MONITOR I response without acceptance");
                if(!i_seen[id])begin
                    i_seen[id]=1;
                    if(win)add("i_response_first_valid");
                    if(i_win[id])begin
                        hist("i_accept_to_first_valid",cycle-i_start[id]);
                        if(i_classified[id])hist(i_hit[id]?"i_hit_response_latency":"i_miss_response_latency",cycle-i_start[id]);
                    end
                end
                if(win && !`C.i_rsp_ready_o)add("i_response_backpressure_cycles");
            end
            if(`C.i_rsp_valid_i && `C.i_rsp_ready_o)begin
                id=int'(`C.i_rsp_id_i);
                if(i_win[id])begin hist("i_accept_to_consume",cycle-i_start[id]);add("i_window_cohort_completed");end
                i_live[id]=0;
                if(win)begin
                    add("i_response_consumed");
                    if(`F.flush_i || `F.discard_q[id])add("i_wrong_path_response_discarded");
                end
            end
            if(`C.i_req_valid_o && `C.i_req_ready_i)begin
                id=int'(`C.i_req_id_o);
                if(i_live[id])$fatal(1,"MONITOR duplicate live I identity");
                if(win && i_last_win)hist("i_request_accept_gap",cycle-i_last);
                if(win)begin add("i_request_accepted");add("prediction_fetch_queries");if(`C.predict_taken)add("prediction_fetch_taken");end
                i_live[id]=1;i_seen[id]=0;i_win[id]=win;i_start[id]=cycle;i_classified[id]=0;i_last=cycle;i_last_win=win;
            end

            // V2: Store lifecycle phase transitions
            if(`C.l_valid && `C.l_ready && `C.l_request.dec.kind==KindStore)begin
                if(store_in_lsu[int'(`C.l_request.owner)])$fatal(1,"MONITOR duplicate Store LSU accept");
                store_in_lsu[int'(`C.l_request.owner)]=1;
                if(win)add("store_lsu_accepted");
            end

            if(`C.d_rsp_valid_i)begin
                id=int'(`C.d_rsp_owner_i);
                if(!d_live[id])$fatal(1,"MONITOR D response without acceptance");
                if(!d_seen[id])begin
                    d_seen[id]=1;
                    if(win)add("d_response_first_valid");
                    if(d_win[id])begin
                        hist("d_accept_to_first_valid",cycle-d_start[id]);
                        hist(d_store[id]?"store_response_latency":"load_response_latency",cycle-d_start[id]);
                        if(d_classified[id])hist(d_hit[id]?"d_hit_response_latency":"d_miss_response_latency",cycle-d_start[id]);
                    end
                end
                if(win && !`C.d_rsp_ready_o)add("d_response_backpressure_cycles");
            end
            if(`C.d_rsp_valid_i && `C.d_rsp_ready_o)begin
                id=int'(`C.d_rsp_owner_i);
                response_cycle[id]=cycle;
                for(int t=0;t<8;t++)if(alive[t])for(int s=0;s<2;s++)
                    if(load_dep[t][s] && !dep_done[t][s] && dep_owner[t][s]==id)dep_response[t][s]=cycle;
                if(d_win[id])begin hist("d_accept_to_consume",cycle-d_start[id]);add("d_window_cohort_completed");end
                d_live[id]=0;
                // V2: Store DCache completion
                if(d_store[id] && store_in_dcache[id])begin
                    store_in_dcache[id]=0;
                    if(win)add("store_dcache_completed");
                end
                if(win)add("d_response_consumed");
            end
            if(`C.d_req_valid_o && `C.d_req_ready_i)begin
                id=int'(`C.d_req_owner_o);
                if(d_live[id])$fatal(1,"MONITOR duplicate live D identity");
                if(win && d_last_win)hist("d_request_accept_gap",cycle-d_last);
                d_live[id]=1;d_seen[id]=0;d_win[id]=win;d_store[id]=`C.d_req_write_o;
                d_start[id]=cycle;d_classified[id]=0;d_last=cycle;d_last_win=win;
                if(win)begin add("d_request_accepted");add(`C.d_req_write_o?"store_request_accepted":"load_request_accepted");end
                // V2: Store transitions LSU → DCache
                if(`C.d_req_write_o)begin
                    if(!store_in_lsu[id] && !store_in_dcache[id])$fatal(1,"MONITOR Store DCache request without LSU phase");
                    store_in_lsu[id]=0;
                    store_in_dcache[id]=1;
                    if(win)add("store_dcache_request_accepted");
                end
            end
            if(`C.m_rsp_valid && m_live)begin
                if(m_win)hist(m_op[2]?"division_request_to_result":"multiply_request_to_result",cycle-m_start);
                if(win)add("m_result");m_live=0;
            end
            if(`C.m_valid && `C.m_ready)begin
                if(m_live)$fatal(1,"MONITOR overlapping M requests");
                m_live=1;m_win=win;m_start=cycle;m_op=int'(`C.ex_q[0].dec.function3);
                if(win)add(m_op[2]?"division_requests":"multiply_requests");
            end
            if(`C.branch_redirect)begin
                if(recovery && recovery_win)add("redirect_recovery_superseded");
                recovery=1;recovery_win=win;recovery_start=cycle;
            end else if(ni>0 && recovery)begin
                if(recovery_win)hist("redirect_to_next_accepted_issue",cycle-recovery_start);
                recovery=0;
            end


            // Operand capture/compute events use stable Owner binding, not register-name guesses.
            for(int n=0;n<2;n++)if(`C.ex_q[n].valid)begin
                tag=int'(`C.ex_q[n].owner);
                if(`C.ex_operands_ready[n] && !computed[tag])begin
                    computed[tag]=1;ready_seen[tag]=1;ready_cycle[tag]=cycle;
                    if(born_window[tag])hist("issue_to_first_compute_ready",cycle-born[tag]);
                    for(int s=0;s<2;s++)if(load_dep[tag][s] && !dep_done[tag][s])begin
                        dep_done[tag][s]=1;
                        if(born_window[tag])begin
                            hist("load_use_issue_to_compute_ready",cycle-born[tag]);
                            if(dep_response[tag][s]!=0)hist("load_return_to_consumer_compute_ready",cycle-dep_response[tag][s]);
                            else add("load_use_missing_response_timestamp");
                        end
                    end
                end
                if(`C.ex_move && ready_seen[tag] && born_window[tag])hist("compute_ready_to_ex_move",cycle-ready_cycle[tag]);
                for(int s=0;s<2;s++)if((s==0 && !`C.ex_q[n].a_ready)||(s==1 && !`C.ex_q[n].b_ready))begin
                    id=s==0?int'(`C.ex_q[n].a_owner):int'(`C.ex_q[n].b_owner);
                    chosen=-1;
                    for(int q=0;q<6;q++)if(`C.producer_valid[q] && int'(`C.producer_owner[q])==id)chosen=q;
                    stage=chosen<0?"unresolved":chosen<2?"wb":chosen<4?"mem":"ex";
                    source_kind=alive[id]?kind_name(kind[id]):"retired_or_unknown";
                    if(win)begin
                        add({"operand_pending_source_stage_",stage});add({"operand_pending_source_kind_",source_kind});
                        if(chosen>=0 && chosen<4 && `C.producer_ready[chosen] && !`C.producer_fault[chosen])begin
                            add({"ex_operand_capture_from_",stage});
                            if(`C.l_done && int'(`C.l_owner)==id)add("ex_operand_capture_from_current_load_return");
                        end
                    end
                end
            end

            if(win)begin
                add("cycles");add($sformatf("issue_%0d",ni));add($sformatf("retire_%0d",nr));
                add("issued_instructions",ni);add("retired_instructions",nr);
                if(`C.flush_fetch)add("flush_events");if(`C.flush_q)add("flush_registered_cycles");
                if(`C.branch_redirect)add("redirect_events");if(`C.trap_event)add("trap_events");
                if(`C.core_kill)add("core_kill_events");if(`C.fence_start)add("fence_start_events");
                hist("fetch_queue_occupancy",int'(`F.count_q));
                hist("fetch_pending_count",int'(`F.pending_q[0])+int'(`F.pending_q[1]));
                if(`F.count_q==0)add("fetch_queue_empty");if(`F.count_q==8)add("fetch_queue_full");
                if(!`C.fetch_valid[0])add("fetch_first_missing_raw");
                if(`C.fetch_valid[0] && !`C.fetch_valid[1])add("fetch_second_missing_raw");
                if(`C.i_req_valid_o && !`C.i_req_ready_i)add("i_request_backpressure_cycles");
                if(!`C.i_req_valid_o)add("fetch_request_not_issued_cycles");
                if(`C.i_req_valid_o && !`C.i_req_ready_i)add("cache_request_not_accepted_cycles");
                if((|`F.pending_q) && !`C.i_rsp_valid_i)add("fetch_waiting_for_response_cycles");
                if(`C.d_req_valid_o && !`C.d_req_ready_i)begin add("d_request_backpressure_cycles");if(`C.d_req_write_o)add("store_request_backpressure_cycles");end
                k=0;for(int t=0;t<8;t++)if(d_live[t])k++;hist("d_outstanding_after_edge",k);
                if(k>1)$fatal(1,"MONITOR D capacity contract violated");
                if(`C.l_busy)add("lsu_busy");if(`C.l_valid && `C.l_ready)add("lsu_internal_accept");
                if(`C.l_done)add("lsu_completion");
                if(`C.u_lsu.state_q==2)begin add("lsu_wait_response");if(`C.u_lsu.write_q)add("store_wait_response_cycles");end

                // V2: Store phase cycle accounting (non-overlapping)
                for(int t=0;t<8;t++)begin
                    if(store_in_lsu[t])add("store_lsu_phase_cycles");
                    if(store_in_dcache[t])add("store_dcache_phase_cycles");
                end
                if(`C.l_busy && `C.u_lsu.write_q)add("store_lsu_busy_cycles");

                if(`C.ex_q[0].valid)add("ex_occupied");
                if(`C.ex_q[1].valid)add("ex_l1_occupied");
                if(`C.ex_q[0].valid && !`C.ex_space)add("ex_downstream_blocked_raw");
                if((`C.mem_q[0].valid || `C.mem_q[1].valid) && !`C.wb_space)add("mem_wait_wb_space");
                if(`C.wb_q[0].valid && !`C.wb_complete[0].done)add("wb_head_unfinished");
                if(`C.retire_policy_blocked)add("retirement_policy_blocked");
                if(!`C.owner_ready)add("owner_shortage_raw");
                if(`C.m_busy)add("m_busy");if(`C.div_block)add("division_busy");
                if(`C.ex_q[0].valid && `C.ex_q[0].dec.kind==KindM && !`C.m_ready)add("m_resource_wait");
                if(`C.serial_live)add("serial_live");if(`C.csr_valid)add("csr_valid_cycles");
                if(`C.irq_pending)add("irq_pending");
                operand_block=(`C.ex_q[0].valid && !`C.ex_operands_ready[0]) || (`C.ex_q[1].valid && !`C.ex_operands_ready[1]);
                if(operand_block)add("ex_operand_wait_raw");
                if(`C.ex_q[0].valid && `C.ex_operands_ready[0] && `C.ex_q[1].valid && !`C.ex_operands_ready[1])add("l0_ready_l1_operand_blocks_group");
                if(`C.l_done)for(int n=0;n<2;n++)if(`C.ex_q[n].valid && `C.ex_a_ready[n] && `C.ex_b_ready[n] && !`C.ex_operands_ready[n] &&
                    ((!`C.ex_q[n].a_ready && `C.ex_q[n].a_owner==`C.l_owner)||(!`C.ex_q[n].b_ready && `C.ex_q[n].b_owner==`C.l_owner)))begin
                    add("load_return_full_capture_but_compute_not_ready");
                    event_trace("load_return_capture_cut",int'(`C.ex_q[n].owner));
                end
                control_block=`C.core_kill || `C.fence_start || `C.flush_q || `C.quiesce_i || `C.irq_pending;
                serial_block=`C.serial_live;
                div_block=`C.div_block || (`C.m_valid && `C.m_ready && `C.ex_q[0].dec.function3[2]);
                occupied=`C.ex_d[0].valid || `C.ex_d[1].valid;
                downstream=`C.ex_q[0].valid && !`C.ex_space;
                source_block=!`C.issue_source_ok[0] || !`C.issue_source_ok[1];
                backend_available=!control_block && !serial_block && !div_block && !occupied;
                if(backend_available && !`C.fetch_valid[0])add("frontend_starved_backend_available");
                if(ni==0)begin
                    if(control_block)primary="control";
                    else if(serial_block)primary="serial";
                    else if(div_block)primary="division";
                    else if(occupied)begin
                        // V2: Refined downstream disambiguation
                        if(downstream && operand_block)primary="ambiguous_operand_and_downstream";
                        else if(downstream)begin
                            if(!`C.wb_space)primary="backend_wb_full";
                            else if(`C.mem_q[0].valid || `C.mem_q[1].valid)primary="backend_mem_occupied";
                            else primary="backend_downstream_unresolved";
                        end else if(operand_block)begin
                            // V2: Distinguish L1 operand blocking group move
                            if(`C.ex_q[1].valid && !`C.ex_operands_ready[1] && `C.ex_q[0].valid && `C.ex_operands_ready[0])
                                primary="l1_operand_blocks_group_move";
                            else primary="data_dependency";
                        end else if(`C.ex_q[0].valid && `C.ex_q[0].dec.kind==KindM && !`C.ex_complete[0].started)primary="m_resource";
                        else if(`C.ex_q[0].valid && !`C.ex_move && `C.ex_operands_ready[0] && `C.ex_space)primary="ex_completion_delay";
                        else primary="ex_occupied_unresolved";
                    end else if(!`C.fetch_valid[0])primary="frontend_no_first";
                    else if(source_block)primary="source_unbound";
                    else if(`C.head_serial && !`C.pipeline_empty)primary="serial_head_drain";
                    else if(!`C.owner_ready)primary="owner_shortage";
                    else primary="unresolved";
                    add({"primary_",primary});
                end
                if(nr==0)begin
                    if(control_block)zero_retire="control";
                    else if(`C.wb_q[0].valid && !`C.wb_complete[0].done)zero_retire={"wb_wait_",kind_name(int'(`C.wb_q[0].dec.kind))};
                    else if(`C.wb_q[0].valid && `C.wb_complete[0].fault)zero_retire="fault";
                    else if(`C.ex_q[0].valid && operand_block)zero_retire="ex_dependency_no_wb_head";
                    else if(`C.ex_q[0].valid || `C.ex_q[1].valid || `C.mem_q[0].valid || `C.mem_q[1].valid)zero_retire="pipeline_transit";
                    else if(!`C.fetch_valid[0])zero_retire="empty_pipeline_no_fetch";
                    else zero_retire="empty_pipeline_with_fetch";
                    add({"zero_retire_",zero_retire});
                end

                raw_hazard=`C.decoded[0].write_rd && `C.decoded[0].rd!=0 &&
                    ((`C.decoded[1].use_rs1 && `C.decoded[1].rs1==`C.decoded[0].rd)||(`C.decoded[1].use_rs2 && `C.decoded[1].rs2==`C.decoded[0].rd));
                waw_hazard=`C.decoded[0].write_rd && `C.decoded[0].rd!=0 && `C.decoded[1].write_rd && `C.decoded[1].rd==`C.decoded[0].rd;
                dual_mem=(`C.decoded[0].kind inside {KindLoad,KindStore}) && (`C.decoded[1].kind inside {KindLoad,KindStore});
                type_ok=(`C.decoded[1].kind==KindAlu || (`C.decoded[0].kind==KindAlu && `C.decoded[1].kind==KindBranch)) &&
                    (`C.decoded[0].kind inside {KindAlu,KindLoad,KindStore,KindM,KindBranch});
                path_ok=`C.fetch_pc[1]==`C.fetch_pc[0]+4 && `C.fetch_next[0]==`C.fetch_pc[1];
                legal_ok=!`C.fetch_error[0] && !`C.fetch_error[1] && !`C.decoded[0].illegal && !`C.decoded[1].illegal;
                expected_pair=`C.DualIssue && `C.fetch_valid[1] && legal_ok && type_ok && path_ok && !`C.head_serial &&
                    `C.issue_source_ok[2] && `C.issue_source_ok[3] && !raw_hazard && !waw_hazard;
                if(expected_pair!==`C.pair_ok)$fatal(1,"MONITOR pair predicate drift");
                if(ni==1)begin
                    if(!`C.fetch_valid[1])why="second_missing";
                    else if(!legal_ok)why="illegal_or_fetch_error";
                    else if(raw_hazard && waw_hazard)why="raw_and_waw";
                    else if(raw_hazard)why="raw";
                    else if(waw_hazard)why="waw";
                    else if(dual_mem)why="dual_memory";
                    else if(!type_ok || `C.head_serial)why="unsupported_type";
                    else if(!path_ok)why="path_discontinuity";
                    else if(!`C.issue_source_ok[2] || !`C.issue_source_ok[3])why="l1_source";
                    else why="unresolved";
                    add({"single_issue_loss_",why});
                    if(`C.fetch_valid[1])begin
                        if(raw_hazard)add("pair_raw_raw");if(waw_hazard)add("pair_waw_raw");
                        if(dual_mem)add("pair_dual_memory_raw");if(!type_ok)add("pair_type_raw");if(!path_ok)add("pair_path_raw");
                    end
                end
            end


            // Commit, cancellation and accepted payloads update independent identity bookkeeping.
            for(int n=0;n<2;n++)if(`T.retired[n].valid)begin
                tag=int'(`C.wb_q[n].owner);check_identity(tag,`T.retired[n].pc,`T.retired[n].insn);
                retired_mask[tag]=1;alive[tag]=0;
                if(born_window[tag])add("issued_window_cohort_retired");
                if(win)begin
                    add($sformatf("retire_physical_l%0d",n));add($sformatf("retired_from_issue_l%0d",issue_lane[tag]));
                    if(kind[tag] inside {1,2,3})begin
                        add("prediction_retired_control_total");
                        add(`C.wb_q[n].predicted_next==`T.retired[n].next_pc?"prediction_retired_control_correct":"prediction_retired_control_wrong");
                    end
                end
            end
            // V3: Load-use execute-acceptance chain, closed when the consumer leaves EX (survives the move).
            // Points are clamped monotone from consumer issue, so the four segments never overlap and sum to the total.
            if(`C.ex_move)for(int n=0;n<2;n++)if(`C.ex_q[n].valid)begin
                tag=int'(`C.ex_q[n].owner);
                if(lu_live[tag] && post_live[tag])begin
                    c_p=(lu_dep[tag][1] && (!lu_dep[tag][0] || ld_rsp[lu_prod[tag][1]]>=ld_rsp[lu_prod[tag][0]])) ? lu_prod[tag][1]:lu_prod[tag][0];
                    if(lu_win[tag])begin
                        if(ld_rsp[c_p]==0)add("t076v3_lu_chain_missing_response");
                        else begin
                            if(ld_acc[c_p]<lu_issue[tag])add("t076v3_lu_chain_load_accepted_before_consumer_issue");
                            c_a=ld_acc[c_p]>lu_issue[tag] ? ld_acc[c_p]:lu_issue[tag];
                            c_rs=ld_rsp[c_p]>c_a ? ld_rsp[c_p]:c_a;
                            c_rd=(ready_seen[tag] && ready_cycle[tag]>c_rs) ? ready_cycle[tag]:c_rs;
                            c_m=cycle>c_rd ? cycle:c_rd;
                            add("t076v3_lu_chain_closed");
                            add($sformatf("t076v3_lu_chain_closed_l%0d_%s",lu_lane[tag],kind_name(lu_kind[tag])));
                            add("t076v3_lu_seg_issue_to_load_accept",c_a-lu_issue[tag]);
                            add("t076v3_lu_seg_load_accept_to_response",c_rs-c_a);
                            add("t076v3_lu_seg_response_to_operand_ready",c_rd-c_rs);
                            add("t076v3_lu_seg_operand_ready_to_ex_move",c_m-c_rd);
                            add("t076v3_lu_total_issue_to_ex_move",c_m-lu_issue[tag]);
                            hist($sformatf("t076v3_lu_total_l%0d",lu_lane[tag]),c_m-lu_issue[tag]);
                            hist("t076v3_lu_load_accept_to_response",c_rs-c_a);
                            hist("t076v3_lu_response_to_operand_ready",c_rd-c_rs);
                        end
                    end
                    lu_live[tag]=0;
                end
            end
            for(int t=0;t<8;t++)if(pre_live[t] && !post_live[t] && !retired_mask[t])begin
                if(!alive[t])$fatal(1,"MONITOR duplicate instruction disappearance");
                if(lu_live[t])begin if(lu_win[t])add("t076v3_lu_chain_cancelled");lu_live[t]=0;end
                if(`C.core_kill)why="core_kill";
                else if(`C.branch_kill_q)why="registered_redirect_kill";
                else if(`C.ex_move && `C.ex_q[1].valid && int'(`C.ex_q[1].owner)==t && `C.ex_q[0].dec.kind==KindBranch &&
                    (`C.ex_complete[0].fault || `C.ex_complete[0].next_pc!=`C.ex_q[0].pc+4))why="taken_branch_l1_prune";
                // T079: an L0 branch resolved in MEM prunes its L1 fallthrough there (same rule, one stage later).
                else if(`C.mem_prune && `C.mem_q[1].valid && int'(`C.mem_q[1].owner)==t)why="deferred_branch_l1_prune";
                else begin why="unresolved";event_trace("unknown_disappearance",t);$fatal(1,"MONITOR unexplained squash");end
                if(win)begin add("cancelled_in_window");add({"cancel_",why});end
                if(born_window[t])add("issued_window_cohort_cancelled");alive[t]=0;
            end
            for(int n=0;n<2;n++)if(`C.issue_fire && n<ni)begin
                tag=int'(`C.new_owner[n]);if(alive[tag])$fatal(1,"MONITOR Owner generation reused while live");
                alive[tag]=1;born_window[tag]=win;born[tag]=cycle;issue_lane[tag]=n;kind[tag]=int'(`C.decoded[n].kind);
                saved_pc[tag]=`C.fetch_pc[n];saved_insn[tag]=`C.fetch_insn[n];computed[tag]=0;ready_seen[tag]=0;response_cycle[tag]=0;
                ex_accepted[tag]=0; // V2: Reset EX acceptance flag
                lu_returned[tag]=0;lu_pend_any[tag]=0;lu_pend_sole[tag]=0; // T076-M
                ld_acc[tag]=0;ld_rsp[tag]=0;lu_live[tag]=0; // V3
                for(int s=0;s<2;s++)begin
                    id=int'(`C.source_owner[2*n+s]);dep_owner[tag][s]=id;dep_done[tag][s]=0;dep_response[tag][s]=0;
                    load_dep[tag][s]=`C.source_bound[2*n+s] && !`C.source_ready[2*n+s] && alive[id] && kind[id]==4;
                    if(load_dep[tag][s] && win)begin
                        add("load_use_bound_operands");
                        // V2: Track Load-use in L1 position
                        if(n==1)begin
                            add("load_use_issued_to_l1");
                            if(`C.ex_q[0].valid)add("load_use_l1_with_l0_occupied");
                        end
                    end
                    if(win && `C.source_bound[2*n+s])begin
                        chosen=-1;for(int q=0;q<6;q++)if(`C.producer_valid[q] && int'(`C.producer_owner[q])==id)chosen=q;
                        stage=chosen<0?"unresolved":chosen<2?"wb":chosen<4?"mem":"ex";
                        if(`C.source_ready[2*n+s])add({"issue_operand_forward_from_",stage});else add({"issue_operand_bound_to_",stage});
                    end
                end
                if(win)begin add($sformatf("issue_l%0d",n));if(n==1)add({"l1_accepted_type_",kind_name(kind[tag])});end
                if(load_dep[tag][0] || load_dep[tag][1])begin // V3 chain registration
                    lu_live[tag]=1;lu_win[tag]=win;lu_issue[tag]=cycle;lu_lane[tag]=n;lu_kind[tag]=kind[tag];
                    for(int s=0;s<2;s++)begin lu_dep[tag][s]=load_dep[tag][s];lu_prod[tag][s]=dep_owner[tag][s];end
                    if(win)add("t076v3_lu_chain_opened");
                end
            end
            for(int t=0;t<8;t++)if(alive[t]!==post_live[t])$fatal(1,"MONITOR post-state/lifecycle mismatch");
        end
    end

    // response-present/request-blocked is an overlap event, not a causal hit-stall claim.
    // Cache-specific observations are elaborated only for the audited real hierarchy.
    if(CacheEnable)begin : cache_observer
        `define IC tb_perf_case.test.dut.u_cache.u_native.gen_cache.u_icache
        `define DC tb_perf_case.test.dut.u_cache.u_native.gen_cache.u_dcache
        longint unsigned wt_start=0;
        longint unsigned cache_cycle=0,previous_i_accept=0;
        bit previous_i_hit=0,previous_i_window=0;
        bit wt_live=0,wt_win=0;
        bit dc_drain_q=0;     // the request currently inside the DCache came from the store buffer
        wire sb_drain_accept; // this edge's DCache acceptance is a store-buffer drain
        if(StoreBuffer)begin : sb_observer
            `define SBP tb_perf_case.test.dut.u_cache.u_store_buffer
            `define SB tb_perf_case.test.dut.u_cache.u_store_buffer.g_buffer
            assign sb_drain_accept=`SB.drain_fire;
            always @(posedge `T.clk)if(!`T.rst && `T.measuring)begin
                hist("sb_occupancy",int'(`SB.count_q));
                if(`SB.buffer_fire)add("sb_buffered_stores");
                if(`SB.drain_fire)add("sb_drains");
                if(`SB.kind_q==2)add("sb_drain_in_dcache_cycles");
                if(`SBP.u_valid_i && `SB.buffered && `SB.full)add("sb_full_store_stall_cycles");
                if(`SBP.u_valid_i && !`SB.buffered && `SB.in_ram && `SB.conflict)add("sb_load_same_word_wait_cycles");
                if(`SBP.u_valid_i && !`SB.buffered && !`SB.in_ram && !`SB.empty)add("sb_ordered_access_wait_cycles");
                if(`SBP.u_valid_i && `SB.pass_allowed && !`SBP.n_ready_i && `SB.kind_q==2)add("sb_cpu_request_waits_for_drain_cycles");
                if(`SBP.u_valid_i && `SB.pass_allowed && !`SBP.n_ready_i && `SB.kind_q!=2)add("sb_cpu_request_waits_for_cache_cycles");
            end
            `undef SB
            `undef SBP
        end else begin : no_sb
            assign sb_drain_accept=1'b0;
        end
        always @(posedge `T.clk)if(!`T.rst)begin
            cache_cycle++;
            if(`T.measuring)begin
                hist("i_cache_state",int'(`IC.state_q));
                hist("i_outstanding_count",int'(`F.pending_q[0])+int'(`F.pending_q[1]));
                hist("d_cache_state",int'(`DC.state_q));
                if(`IC.state_q inside {4,5})add("i_fill_cycles");
                if(`DC.state_q inside {4,5})add("d_fill_cycles");
                if(`IC.fill_return)add("i_refill_beats");if(`DC.fill_return)add("d_refill_beats");
                if(`DC.write_q && (`DC.state_q inside {2,3}))add("store_write_through_wait_cycles");
                if(`IC.rsp_valid_o && `C.i_req_valid_o && !`C.i_req_ready_i)add("i_response_present_and_request_blocked");
            end
            if(`IC.state_q==1 && `IC.cached_q && !`IC.reject_q)begin
                i_classified[int'(`IC.id_q)]=1;i_hit[int'(`IC.id_q)]=`IC.hit0 || `IC.hit1;
                if(i_win[int'(`IC.id_q)] && previous_i_window && i_hit[int'(`IC.id_q)] && previous_i_hit)
                    hist("i_consecutive_hits_request_accept_gap",i_start[int'(`IC.id_q)]-previous_i_accept);
                previous_i_accept=i_start[int'(`IC.id_q)];previous_i_hit=i_hit[int'(`IC.id_q)];previous_i_window=i_win[int'(`IC.id_q)];
                if(`T.measuring)add(i_hit[int'(`IC.id_q)]?"i_cache_hits":"i_cache_misses");
            end
            if(`DC.state_q==1 && `DC.cached_q && !`DC.reject_q && dc_drain_q)begin
                if(`T.measuring)add((`DC.hit0 || `DC.hit1)?"sb_drain_dcache_hits":"sb_drain_dcache_misses");
            end else if(`DC.state_q==1 && `DC.cached_q && !`DC.reject_q)begin
                d_classified[int'(`DC.id_q)]=1;d_hit[int'(`DC.id_q)]=`DC.hit0 || `DC.hit1;
                // V2: DCache consecutive hit gap tracking
                if(d_win[int'(`DC.id_q)] && previous_d_window && d_hit[int'(`DC.id_q)] && previous_d_hit)begin
                    hist("d_consecutive_hits_request_accept_gap",d_start[int'(`DC.id_q)]-previous_d_accept_hit);
                end
                if(d_hit[int'(`DC.id_q)])begin
                    previous_d_accept_hit=d_start[int'(`DC.id_q)];
                    previous_d_hit=1;
                end else begin
                    previous_d_hit=0;
                end
                previous_d_accept=d_start[int'(`DC.id_q)];
                previous_d_window=d_win[int'(`DC.id_q)];
                if(`T.measuring)add(d_hit[int'(`DC.id_q)]?"d_cache_hits":"d_cache_misses");
            end
            // Update after this edge's Lookup classification (a same-edge accept belongs to the next request).
            if(`DC.req_valid_i && `DC.req_ready_o)dc_drain_q=sb_drain_accept;
            if(`DC.rsp_valid_o && `DC.rsp_ready_i)begin
                if(`T.measuring)begin
                    add("dcache_response_consumed");
                    if(`C.d_req_valid_o) add("next_cpu_request_ready_on_response_consume");
                    if(`DC.req_valid_i && `DC.req_ready_o) add("same_edge_response_consume_and_dcache_accept");
                    else if(`C.d_req_valid_o) add("next_request_waiting_at_response_consume");
                end
            end
            if(`T.measuring)begin
                case(`DC.state_q)
                    0:add("dcache_idle_cycles");
                    1:add("dcache_lookup_cycles");
                    2:add("dcache_send_cycles");
                    3:add("dcache_wait_cycles");
                    4,5:add("dcache_fill_cycles");
                    6:add("dcache_response_cycles");
                    default:add("dcache_maintenance_cycles");
                endcase
                if(`C.l_valid && !`C.l_ready) add("cpu_request_blocked_by_lsu");
                if(`C.d_req_valid_o && !`C.d_req_ready_i) add("lsu_request_waiting_for_dcache");
            end
            if(`DC.mem_valid_i && `DC.mem_ready_o && wt_live)begin
                if(wt_win)hist("store_backing_accept_to_ack",cache_cycle-wt_start);
                wt_live=0;
            end
            if(`DC.mem_valid_o && `DC.mem_ready_i && `DC.mem_write_o)begin
                if(wt_live)$fatal(1,"MONITOR duplicate backing store");
                if(dc_drain_q && `T.measuring)add("sb_drain_backing_writes");
                wt_live=1;wt_win=`T.measuring;wt_start=cache_cycle;
            end
            if((IBypass || DBypass) && `T.measuring && (`C.sync_o ||
                (`C.d_req_valid_o && `C.d_req_addr_o[31:6]==(32'h40000100>>6))))$fatal(1,"ABLATION timed maintenance outside experiment scope");
        end
        `undef IC
        `undef DC
    end
    final begin
        for(int t=0;t<8;t++)if(lu_live[t] && lu_win[t])add("t076v3_lu_chain_live_at_end");
        for(int t=0;t<8;t++)if(alive[t] && born_window[t])add("issued_window_cohort_live_at_run_end");
        for(int t=0;t<2;t++)if(i_live[t] && i_win[t])add("i_window_cohort_censored");
        for(int t=0;t<8;t++)if(d_live[t] && d_win[t])add("d_window_cohort_censored");
        if(recovery && recovery_win)add("redirect_recovery_censored");
        if(m_live && m_win)add("m_result_censored");
        metrics=$fopen("monitor.log","w");
        $fdisplay(metrics,"# Monitor V4: V3 + store-buffer drain separation (Load-use chain, Store phases, DCache hit gaps, backend disambiguation)");
        foreach(counters[name])$fdisplay(metrics,"C %s %0d",name,counters[name]);
        foreach(histograms[key])$fdisplay(metrics,"H %s %0d",key,histograms[key]);
        $fclose(metrics);$fclose(trace);
        $display("MONITOR_V2_DONE cycles=%0d accepted=%0d retired=%0d",counters["cycles"],counters["issued_instructions"],counters["retired_instructions"]);
    end
endmodule
`undef C
`undef T
`undef F

