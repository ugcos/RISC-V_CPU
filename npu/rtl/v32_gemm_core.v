`timescale 1ns/1ps
module v32_gemm_core #(
    parameter P=4, parameter P_ROWS=P, parameter P_COLS=P,
    parameter MAX_M=16, parameter MAX_N=16,
    parameter MAX_K=64, parameter K_BLOCK=16, parameter ACC_W=32, parameter ELEM_W=8,
    parameter ENABLE_WIDE_B=0, ENABLE_WIDE_A=0,
    parameter ENABLE_TILE_PIPE=0,
    // V4.1 H1: two C accumulator sets. The core (port A: tile commit, scalar
    // read/STORE) uses set c_wsel, the row-read port B (output pipe) set c_rsel.
    // 0 = single set, circuit unchanged.
    parameter ENABLE_C_PINGPONG=0
) (
    input wire clk, input wire rst_n, input wire soft_clear, input wire start,
    input wire [31:0] matrix_m, matrix_n, matrix_k, timeout_cycles,
    input wire compute_a_buffer, compute_b_buffer, accumulate, tile_pipe_enable,
    output reg busy, output reg done, output reg [3:0] error_code,
    output reg [31:0] perf_cycles, output reg [31:0] feed_cycles,
    output reg [31:0] drain_cycles, output reg [31:0] store_cycles,
    output reg [31:0] perf_pe_active,
    // Dual operand banks: loader may write only a bank not owned by compute.
    // External K slices use accumulate=1 for partial-sum read/modify/write.
    // Host element index: A[row*MAX_K+k], BT[col*MAX_K+k], C[row*MAX_N+col].
    input wire host_we, input wire [1:0] host_sel, input wire host_buffer,
    input wire [31:0] host_index, input wire [ELEM_W-1:0] host_wdata,
    input wire [P_COLS*ELEM_W-1:0] host_word_data,
    input wire [31:0] host_bytes,
    input wire [31:0] c_read_index,
    output wire [ACC_W-1:0] host_rdata,
    // Independent one-clock row read; col_base is P_COLS aligned.
    // Matrix tail lanes are masked by the consumer; storage tail is zero.
    input wire [31:0] c_read_row_index, c_read_col_base,
    output wire [P_COLS*ACC_W-1:0] c_row_data,
    input wire c_wsel, c_rsel
);
    localparam IDLE=0, CLEAR_TILE=1, RUN=2, NEXT_K=3, STORE=4, NEXT_TILE=5, READ_ACC=6, PIPE_RUN=7;
    localparam MAX_TILES=((MAX_M+P_ROWS-1)/P_ROWS)*((MAX_N+P_COLS-1)/P_COLS);
    localparam TAG_W=(MAX_TILES<2)?1:$clog2(MAX_TILES+1);
    localparam C_GROUPS=(MAX_N+P_COLS-1)/P_COLS;
    reg [2:0] state;
    reg [31:0] m,n,k,limit_cycles;
    reg [31:0] tile_row,tile_col,k_base,block_len,tick,store_index;
    reg pending;
    reg active_a,active_b,accumulate_run,pipe_run;
    reg pipe_launch_valid,pipe_rows_done;
    reg [TAG_W-1:0] pipe_tile_id,pipe_launched,pipe_commit_id;
    reg [31:0] pipe_commit_row,pipe_commit_col,pipe_row_lane;
    reg pending_first,pending_last;
    reg [TAG_W-1:0] pending_tag;
    reg [P_ROWS-1:0] pending_rows;
    reg [P_COLS-1:0] pending_cols;
    wire timeout_now=busy && (limit_cycles!=0) && (perf_cycles+1>=limit_cycles);
    wire pipe_start=!busy && start && ENABLE_TILE_PIPE && tile_pipe_enable && !accumulate;
    wire pipe_flush=soft_clear || pipe_start || (pipe_run && timeout_now);
    wire mesh_enable=(state==RUN || state==PIPE_RUN);
    wire issue = ((state==RUN) && (tick<block_len)) ||
        ((state==PIPE_RUN) && pipe_launch_valid && (tick<k));
    wire [31:0] pipe_ii_k=(k>P_ROWS)?k:P_ROWS;
    wire [31:0] pipe_ii=(pipe_ii_k>P_COLS)?pipe_ii_k:P_COLS;
    wire [31:0] a_addr=(tile_row/P_ROWS)*MAX_K+k_base+tick;
    wire [31:0] b_addr=(tile_col/P_COLS)*MAX_K+k_base+tick;
    wire [31:0] a_host_bank=(host_index/MAX_K)%P_ROWS;
    wire [31:0] b_host_bank=(host_index/MAX_K)%P_COLS;
    wire [31:0] a_host_addr=(host_index/(MAX_K*P_ROWS))*MAX_K+(host_index%MAX_K);
    wire [31:0] b_host_addr=(host_index/(MAX_K*P_COLS))*MAX_K+(host_index%MAX_K);
    wire [P_ROWS*ELEM_W-1:0] a_pair[0:1];
    wire [P_COLS*ELEM_W-1:0] b_pair[0:1];
    wire [P_ROWS*ELEM_W-1:0] avec=a_pair[active_a];
    wire [P_COLS*ELEM_W-1:0] bvec=b_pair[active_b];
    wire [P_ROWS*P_COLS*ACC_W-1:0] sums;
    wire pe_mac_active;
    wire [P_ROWS*P_COLS*ACC_W-1:0] shadow_data;
    wire [P_ROWS*P_COLS-1:0] shadow_valid;
    wire [P_ROWS*P_COLS*TAG_W-1:0] shadow_owner;
    reg [P_ROWS*P_COLS-1:0] shadow_consume;
    wire mesh_pipeline_active;
    reg pipe_row_ready;
    integer sr,sc;
    wire [31:0] pipe_out_row=pipe_commit_row+pipe_row_lane;
    wire [31:0] pipe_c_addr=pipe_out_row*C_GROUPS+pipe_commit_col/P_COLS;
    wire pipe_row_commit=(state==PIPE_RUN) && busy && !pipe_rows_done &&
        pipe_commit_id<pipe_launched && pipe_row_ready && !soft_clear && !timeout_now;
    always @* begin
        pipe_row_ready=1'b1;
        shadow_consume={P_ROWS*P_COLS{1'b0}};
        // Static PE indices let synthesis prove every shadow access is in
        // range; the row selector only chooses one already bounded row.
        for(sr=0;sr<P_ROWS;sr=sr+1)begin
            if(pipe_row_lane==sr)begin
                for(sc=0;sc<P_COLS;sc=sc+1)begin
                    if(pipe_out_row<m && pipe_commit_col+sc<n &&
                       (!shadow_valid[sr*P_COLS+sc] ||
                        shadow_owner[(sr*P_COLS+sc)*TAG_W+:TAG_W]!=pipe_commit_id))
                        pipe_row_ready=1'b0;
                    if(pipe_row_commit && pipe_out_row<m && pipe_commit_col+sc<n)
                        shadow_consume[sr*P_COLS+sc]=1'b1;
                end
            end
        end
    end
    localparam C_DEPTH=MAX_M*C_GROUPS;
    localparam C_ADDR_W=(C_DEPTH<=1)?1:$clog2(C_DEPTH);
    localparam C_SETS=ENABLE_C_PINGPONG?2:1;
    localparam C_IDX_W=ENABLE_C_PINGPONG?C_ADDR_W+1:C_ADDR_W;
    // Set-qualified physical index: with ping-pong the set is the MSB above a
    // power-of-two-padded C_ADDR_W field, so the two sets never overlap.
    function [C_IDX_W-1:0] c_idx;
        input sel; input [31:0] addr;
        begin
            if(ENABLE_C_PINGPONG) c_idx={sel,addr[C_ADDR_W-1:0]};
            else c_idx=addr[C_IDX_W-1:0];
        end
    endfunction
    localparam C_BANK_W=(P_COLS<=1)?1:$clog2(P_COLS);
    wire [31:0] out_row=tile_row+store_index/P_COLS;
    wire [31:0] out_col=tile_col+store_index%P_COLS;
    wire [31:0] c_store_index=out_row*MAX_N+out_col;
    // During STORE, port A reads and writes the same location. Port B remains
    // the row-read port, so each bank has a realizable true-dual-port contract.
    // Scalar host reads are consumed only while the core is idle.
    wire [31:0] c_port_index=(state==READ_ACC || state==STORE)?c_store_index:c_read_index;
    wire [31:0] c_port_col=c_port_index%MAX_N;
    wire [31:0] c_port_bank=c_port_col%P_COLS;
    wire [31:0] c_port_addr=(c_port_index/MAX_N)*C_GROUPS+c_port_col/P_COLS;
    wire [31:0] c_store_bank=out_col%P_COLS;
    wire [31:0] c_store_addr=out_row*C_GROUPS+out_col/P_COLS;
    wire [31:0] c_row_addr=c_read_row_index*C_GROUPS+c_read_col_base/P_COLS;
    wire c_row_aligned=(c_read_col_base%P_COLS)==0;
    wire c_write=(state==STORE) && busy && !soft_clear &&
        !((limit_cycles!=0)&&(perf_cycles+1>=limit_cycles)) && (out_row<m) && (out_col<n);
    reg [C_BANK_W-1:0] c_bank_latched;
    wire [P_COLS*ACC_W-1:0] c_scalar_data;
    wire [ACC_W-1:0] cq=c_scalar_data[c_bank_latched*ACC_W+:ACC_W];
    assign host_rdata=cq;
    always @(posedge clk)c_bank_latched<=c_port_bank[C_BANK_W-1:0];
    genvar g,h;
    generate for(g=0;g<P_COLS;g=g+1) begin: c_banks
        // One scalar read/write port plus one independent synchronous row read.
        // Read-first scalar behaviour is the same as the historical cmem.
        reg [ACC_W-1:0] mem[0:(ENABLE_C_PINGPONG ? (C_SETS<<C_ADDR_W) : C_DEPTH)-1];
        reg [ACC_W-1:0] scalar_q,row_q;
        always @(posedge clk)begin
            scalar_q<=(state==PIPE_RUN) ? mem[c_idx(c_wsel,pipe_c_addr)] :
                (c_port_index<MAX_M*MAX_N ? mem[c_idx(c_wsel,c_port_addr)] : {ACC_W{1'bx}});
            if(pipe_row_commit && pipe_out_row<m && pipe_commit_col+g<n)
                mem[c_idx(c_wsel,pipe_c_addr)]<=shadow_data[(pipe_row_lane*P_COLS+g)*ACC_W+:ACC_W];
            else if(c_write && c_store_bank==g)
                mem[c_idx(c_wsel,c_store_addr)]<=accumulate_run ?
                    cq+sums[store_index*ACC_W+:ACC_W] : sums[store_index*ACC_W+:ACC_W];
        end
        always @(posedge clk)begin
            row_q<=(c_read_row_index<MAX_M && c_row_aligned && c_read_col_base+g<MAX_N) ?
                mem[c_idx(c_rsel,c_row_addr)] : {ACC_W{1'b0}};
        end
        assign c_scalar_data[g*ACC_W+:ACC_W]=scalar_q;
        assign c_row_data[g*ACC_W+:ACC_W]=row_q;
    end
    for(h=0;h<2;h=h+1) begin: buffers
        for(g=0;g<P_ROWS;g=g+1) begin: a_banks
            if(ENABLE_WIDE_A)begin: wide
                v33_operand_bank #(.P_BYTES(P_COLS),.BYTE_W(ELEM_W),.DEPTH(((MAX_M+P_ROWS-1)/P_ROWS)*MAX_K)) a_ram(
                    .clk(clk),.host_we(host_we && host_sel==0 && host_buffer==h && !(busy && active_a==h) && a_host_bank==g),
                    .host_addr(a_host_addr),.host_data(host_word_data),.host_count(host_bytes),
                    .compute_en(issue && active_a==h),.compute_addr(a_addr),.compute_data(a_pair[h][g*ELEM_W+:ELEM_W]));
            end else begin: scalar
            npu_bank_ram #(.WIDTH(ELEM_W),.DEPTH(((MAX_M+P_ROWS-1)/P_ROWS)*MAX_K)) a_ram(
                .clk(clk),.host_we(host_we && host_sel==0 && host_buffer==h &&
                    !(busy && active_a==h) && a_host_bank==g),
                .host_addr(a_host_addr),.host_wdata(host_wdata),.host_rdata(),
                .compute_en(issue && active_a==h),.compute_addr(a_addr),
                .compute_rdata(a_pair[h][g*ELEM_W+:ELEM_W]));
            end
        end
        for(g=0;g<P_COLS;g=g+1) begin: b_banks
            if(ENABLE_WIDE_B)begin: wide
                v33_operand_bank #(.P_BYTES(P_COLS),.BYTE_W(ELEM_W),.DEPTH(((MAX_N+P_COLS-1)/P_COLS)*MAX_K)) b_ram(
                    .clk(clk),.host_we(host_we && host_sel==1 && host_buffer==h && !(busy && active_b==h) && b_host_bank==g),
                    .host_addr(b_host_addr),.host_data(host_word_data),.host_count(host_bytes),
                    .compute_en(issue && active_b==h),.compute_addr(b_addr),.compute_data(b_pair[h][g*ELEM_W+:ELEM_W]));
            end else begin: scalar
            npu_bank_ram #(.WIDTH(ELEM_W),.DEPTH(((MAX_N+P_COLS-1)/P_COLS)*MAX_K)) b_ram(
                .clk(clk),.host_we(host_we && host_sel==1 && host_buffer==h &&
                    !(busy && active_b==h) && b_host_bank==g),
                .host_addr(b_host_addr),.host_wdata(host_wdata),.host_rdata(),
                .compute_en(issue && active_b==h),.compute_addr(b_addr),
                .compute_rdata(b_pair[h][g*ELEM_W+:ELEM_W]));
            end
        end
    end endgenerate
    // Row r and column c have r/c enabled-clock skew before the mesh.
    wire [P_ROWS*ELEM_W-1:0] skew_a;
    wire [P_COLS*ELEM_W-1:0] skew_b;
    wire [P_ROWS-1:0] skew_av;
    wire [P_COLS-1:0] skew_bv;
    wire [P_ROWS-1:0] skew_af,skew_al;
    wire [P_COLS-1:0] skew_bf,skew_bl;
    wire [P_ROWS*TAG_W-1:0] skew_at;
    wire [P_COLS*TAG_W-1:0] skew_bt;
    wire pipe_empty=!(pending || (|skew_av) || (|skew_bv) || mesh_pipeline_active || (|shadow_valid));
    generate for(g=0;g<P_ROWS;g=g+1) begin: a_skew
        if(g==0) begin: direct_lane
            assign skew_a[g*ELEM_W+:ELEM_W]=avec[g*ELEM_W+:ELEM_W];
            assign skew_av[g]=pending && (pipe_run?pending_rows[g]:tile_row<m);
            assign skew_af[g]=pending_first;assign skew_al[g]=pending_last;
            assign skew_at[g*TAG_W+:TAG_W]=pending_tag;
        end else begin: delayed_lane
            reg [ELEM_W-1:0] data[0:g-1];reg [g-1:0] valid,first,last;
            reg [TAG_W-1:0] tag[0:g-1];
            integer d;
            always @(posedge clk or negedge rst_n)begin
                if(!rst_n)begin valid<=0;first<=0;last<=0;for(d=0;d<g;d=d+1)begin data[d]<=0;tag[d]<=0;end end
                else if(pipe_flush || state==CLEAR_TILE)begin valid<=0;first<=0;last<=0;for(d=0;d<g;d=d+1)begin data[d]<=0;tag[d]<=0;end end
                else if(mesh_enable)begin
                    data[0]<=avec[g*ELEM_W+:ELEM_W];valid[0]<=pending && (pipe_run?pending_rows[g]:tile_row+g<m);
                    first[0]<=pending_first;last[0]<=pending_last;tag[0]<=pending_tag;
                    for(d=1;d<g;d=d+1)begin data[d]<=data[d-1];valid[d]<=valid[d-1];
                        first[d]<=first[d-1];last[d]<=last[d-1];tag[d]<=tag[d-1];end
                end
            end
            assign skew_a[g*ELEM_W+:ELEM_W]=data[g-1];assign skew_av[g]=valid[g-1];
            assign skew_af[g]=first[g-1];assign skew_al[g]=last[g-1];assign skew_at[g*TAG_W+:TAG_W]=tag[g-1];
        end
    end
    for(g=0;g<P_COLS;g=g+1) begin: b_skew
        if(g==0) begin: direct_lane
            assign skew_b[g*ELEM_W+:ELEM_W]=bvec[g*ELEM_W+:ELEM_W];
            assign skew_bv[g]=pending && (pipe_run?pending_cols[g]:tile_col<n);
            assign skew_bf[g]=pending_first;assign skew_bl[g]=pending_last;
            assign skew_bt[g*TAG_W+:TAG_W]=pending_tag;
        end else begin: delayed_lane
            reg [ELEM_W-1:0] data[0:g-1];reg [g-1:0] valid,first,last;
            reg [TAG_W-1:0] tag[0:g-1];
            integer d;
            always @(posedge clk or negedge rst_n)begin
                if(!rst_n)begin valid<=0;first<=0;last<=0;for(d=0;d<g;d=d+1)begin data[d]<=0;tag[d]<=0;end end
                else if(pipe_flush || state==CLEAR_TILE)begin valid<=0;first<=0;last<=0;for(d=0;d<g;d=d+1)begin data[d]<=0;tag[d]<=0;end end
                else if(mesh_enable)begin
                    data[0]<=bvec[g*ELEM_W+:ELEM_W];valid[0]<=pending && (pipe_run?pending_cols[g]:tile_col+g<n);
                    first[0]<=pending_first;last[0]<=pending_last;tag[0]<=pending_tag;
                    for(d=1;d<g;d=d+1)begin data[d]<=data[d-1];valid[d]<=valid[d-1];
                        first[d]<=first[d-1];last[d]<=last[d-1];tag[d]<=tag[d-1];end
                end
            end
            assign skew_b[g*ELEM_W+:ELEM_W]=data[g-1];assign skew_bv[g]=valid[g-1];
            assign skew_bf[g]=first[g-1];assign skew_bl[g]=last[g-1];assign skew_bt[g*TAG_W+:TAG_W]=tag[g-1];
        end
    end endgenerate
    v32_systolic_array #(.P_ROWS(P_ROWS),.P_COLS(P_COLS),.ACC_W(ACC_W),.ELEM_W(ELEM_W),.TAG_W(TAG_W),
        .ENABLE_TILE_PIPE(ENABLE_TILE_PIPE)) array(
        .clk(clk),.rst_n(rst_n),.clear(pipe_flush || state==CLEAR_TILE),.enable(mesh_enable),.token_mode(pipe_run),
        .a_left(skew_a),.b_top(skew_b),.a_valid(skew_av),.b_valid(skew_bv),
        .a_first(skew_af),.a_last(skew_al),.b_first(skew_bf),.b_last(skew_bl),.a_tag(skew_at),.b_tag(skew_bt),
        .shadow_consume(shadow_consume),.shadow_data(shadow_data),.shadow_valid(shadow_valid),.shadow_owner(shadow_owner),
        .pipeline_active(mesh_pipeline_active),.sums(sums),.mac_active(pe_mac_active));
    integer lane;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state<=IDLE; busy<=0; done<=0; error_code<=0;
            perf_cycles<=0; feed_cycles<=0; drain_cycles<=0; store_cycles<=0;perf_pe_active<=0;
            m<=0;n<=0;k<=0;limit_cycles<=0;
            tile_row<=0;tile_col<=0;k_base<=0;block_len<=0;tick<=0;store_index<=0;
            pending<=0;active_a<=0;active_b<=0;accumulate_run<=0;pipe_run<=0;
            pending_first<=0;pending_last<=0;pending_tag<=0;pending_rows<=0;pending_cols<=0;
            pipe_launch_valid<=0;pipe_rows_done<=0;pipe_tile_id<=0;pipe_launched<=0;pipe_commit_id<=0;
            pipe_commit_row<=0;pipe_commit_col<=0;pipe_row_lane<=0;
        end else if (soft_clear) begin
            state<=IDLE;busy<=0;done<=0;error_code<=0;
            perf_cycles<=0;feed_cycles<=0;drain_cycles<=0;store_cycles<=0;perf_pe_active<=0;pending<=0;
            tile_row<=0;tile_col<=0;k_base<=0;tick<=0;store_index<=0;
            pipe_run<=0;pending_first<=0;pending_last<=0;pending_tag<=0;pending_rows<=0;pending_cols<=0;
            pipe_launch_valid<=0;pipe_rows_done<=0;pipe_tile_id<=0;pipe_launched<=0;pipe_commit_id<=0;
            pipe_commit_row<=0;pipe_commit_col<=0;pipe_row_lane<=0;
        end else begin
            pending<=issue;
            pending_first<=issue && tick==0;
            pending_last<=issue && tick==k-1;
            pending_tag<=pipe_tile_id;
            for(lane=0;lane<P_ROWS;lane=lane+1)pending_rows[lane]<=tile_row+lane<m;
            for(lane=0;lane<P_COLS;lane=lane+1)pending_cols[lane]<=tile_col+lane<n;
            if (busy) begin
                perf_cycles<=perf_cycles+1;
                if(pe_mac_active)perf_pe_active<=perf_pe_active+1;
                if ((limit_cycles!=0) && (perf_cycles+1>=limit_cycles)) begin
                    busy<=0;done<=0;error_code<=2;state<=IDLE;pending<=0;
                    pipe_launch_valid<=0;pipe_rows_done<=0;pending_first<=0;pending_last<=0;
                    pending_rows<=0;pending_cols<=0;pipe_launched<=0;pipe_commit_id<=0;
                end else case(state)
                    PIPE_RUN: begin
                        if(issue)feed_cycles<=feed_cycles+1;
                        else drain_cycles<=drain_cycles+1;
                        if(issue && tick==0)pipe_launched<=pipe_launched+1'b1;
                        if(pipe_launch_valid)begin
                            if(tick+1>=pipe_ii)begin
                                tick<=0;
                                if(tile_col+P_COLS<n)begin tile_col<=tile_col+P_COLS;pipe_tile_id<=pipe_tile_id+1'b1;end
                                else if(tile_row+P_ROWS<m)begin tile_row<=tile_row+P_ROWS;tile_col<=0;pipe_tile_id<=pipe_tile_id+1'b1;end
                                else pipe_launch_valid<=0;
                            end else tick<=tick+1;
                        end
                        if(pipe_row_commit)begin
                            if(pipe_out_row<m)store_cycles<=store_cycles+1;
                            if(pipe_row_lane+1<P_ROWS)pipe_row_lane<=pipe_row_lane+1;
                            else begin
                                pipe_row_lane<=0;pipe_commit_id<=pipe_commit_id+1'b1;
                                if(pipe_commit_col+P_COLS<n)pipe_commit_col<=pipe_commit_col+P_COLS;
                                else if(pipe_commit_row+P_ROWS<m)begin pipe_commit_row<=pipe_commit_row+P_ROWS;pipe_commit_col<=0;end
                                else pipe_rows_done<=1;
                            end
                        end
                        if(pipe_rows_done && pipe_empty)begin busy<=0;done<=1;state<=IDLE;end
                    end
                    CLEAR_TILE: begin
                        k_base<=0;tick<=0;block_len<=(k<K_BLOCK)?k:K_BLOCK;
                        state<=RUN;
                    end
                    RUN: begin
                        if (tick<block_len) feed_cycles<=feed_cycles+1;
                        else drain_cycles<=drain_cycles+1;
                        tick<=tick+1;
                        if (tick==block_len+P_ROWS+P_COLS) state<=NEXT_K;
                    end
                    NEXT_K: begin
                        if (k_base+block_len<k) begin
                            k_base<=k_base+block_len;
                            block_len<=((k-k_base-block_len)<K_BLOCK)?(k-k_base-block_len):K_BLOCK;
                            tick<=0;state<=RUN;
                        end else begin store_index<=0;state<=accumulate_run ? READ_ACC : STORE;end
                    end
                    READ_ACC: state<=STORE;
                    STORE: begin
                        store_cycles<=store_cycles+1;
                        if(store_index==P_ROWS*P_COLS-1) state<=NEXT_TILE;
                        else begin store_index<=store_index+1;if(accumulate_run)state<=READ_ACC;end
                    end
                    NEXT_TILE: begin
                        if(tile_col+P_COLS<n) begin tile_col<=tile_col+P_COLS;state<=CLEAR_TILE;end
                        else if(tile_row+P_ROWS<m) begin tile_row<=tile_row+P_ROWS;tile_col<=0;state<=CLEAR_TILE;end
                        else begin busy<=0;done<=1;state<=IDLE;end
                    end
                    default: begin busy<=0;done<=0;error_code<=3;state<=IDLE;end
                endcase
            end else if(start) begin
                done<=0;error_code<=0;perf_cycles<=0;feed_cycles<=0;drain_cycles<=0;store_cycles<=0;perf_pe_active<=0;
                if(matrix_m==0 || matrix_n==0 || matrix_k==0 ||
                   matrix_m>MAX_M || matrix_n>MAX_N || matrix_k>MAX_K) begin
                    error_code<=1;done<=1;state<=IDLE;
                end else begin
                    m<=matrix_m;n<=matrix_n;k<=matrix_k;limit_cycles<=timeout_cycles;
                    tile_row<=0;tile_col<=0;k_base<=0;tick<=0;store_index<=0;
                    busy<=1;state<=pipe_start?PIPE_RUN:CLEAR_TILE;
                    active_a<=compute_a_buffer;active_b<=compute_b_buffer;accumulate_run<=accumulate;
                    pipe_run<=pipe_start;
                    pipe_launch_valid<=pipe_start;pipe_rows_done<=0;pipe_tile_id<=0;pipe_launched<=0;pipe_commit_id<=0;
                    pipe_commit_row<=0;pipe_commit_col<=0;pipe_row_lane<=0;
                    pending<=0;pending_first<=0;pending_last<=0;pending_rows<=0;pending_cols<=0;
                end
            end
        end
    end
endmodule

// S1 rectangular mesh; clear/run timing intentionally stays V3.1-compatible.
module v32_systolic_array #(
    parameter P_ROWS=4,parameter P_COLS=4,parameter ACC_W=32,parameter ELEM_W=8,
    parameter TAG_W=1,parameter ENABLE_WIDE_B=0, ENABLE_WIDE_A=0,
    parameter ENABLE_TILE_PIPE=0
)(
    input wire clk,rst_n,clear,enable,token_mode,
    input wire [P_ROWS*ELEM_W-1:0] a_left,
    input wire [P_COLS*ELEM_W-1:0] b_top,
    input wire [P_ROWS-1:0] a_valid,input wire [P_COLS-1:0] b_valid,
    input wire [P_ROWS-1:0] a_first,a_last,input wire [P_COLS-1:0] b_first,b_last,
    input wire [P_ROWS*TAG_W-1:0] a_tag,input wire [P_COLS*TAG_W-1:0] b_tag,
    input wire [P_ROWS*P_COLS-1:0] shadow_consume,
    output wire [P_ROWS*P_COLS*ACC_W-1:0] shadow_data,
    output wire [P_ROWS*P_COLS-1:0] shadow_valid,
    output wire [P_ROWS*P_COLS*TAG_W-1:0] shadow_owner,
    output wire pipeline_active,
    output wire [P_ROWS*P_COLS*ACC_W-1:0] sums,output wire mac_active
);
    localparam PROD_W=ELEM_W+ELEM_W;
    wire [ELEM_W-1:0] a_link[0:P_ROWS*P_COLS-1],b_link[0:P_ROWS*P_COLS-1];
    wire av_link[0:P_ROWS*P_COLS-1],bv_link[0:P_ROWS*P_COLS-1];
    wire af_link[0:P_ROWS*P_COLS-1],bf_link[0:P_ROWS*P_COLS-1];
    wire al_link[0:P_ROWS*P_COLS-1],bl_link[0:P_ROWS*P_COLS-1];
    wire [TAG_W-1:0] at_link[0:P_ROWS*P_COLS-1],bt_link[0:P_ROWS*P_COLS-1];
    wire [P_ROWS*P_COLS-1:0] mac_flags;
    wire [P_ROWS*P_COLS-1:0] token_flags;
    assign pipeline_active=|token_flags;
    assign mac_active=enable && !clear && (|mac_flags);
    genvar r,c;
    generate for(r=0;r<P_ROWS;r=r+1)begin: rows
        for(c=0;c<P_COLS;c=c+1)begin: cols
            wire signed [ELEM_W-1:0] ai,bi;
            wire av,bv,af,bf,al,bl;
            wire [TAG_W-1:0] at,bt;
            reg signed [ELEM_W-1:0] ao,bo;
            reg avo,bvo,afo,bfo,alo,blo;
            reg [TAG_W-1:0] ato,bto;
            reg signed [ACC_W-1:0] accumulator;
            wire signed [PROD_W-1:0] product=ai*bi;
            wire signed [ACC_W-1:0] extended_product=product;
            wire signed [ACC_W-1:0] next_acc=(ENABLE_TILE_PIPE && token_mode && af) ?
                extended_product : accumulator+extended_product;
            if(c==0)begin: left_edge
                assign ai=a_left[r*ELEM_W+:ELEM_W];assign av=a_valid[r];
                assign af=a_first[r];assign al=a_last[r];assign at=a_tag[r*TAG_W+:TAG_W];
            end else begin: from_west
                assign ai=a_link[r*P_COLS+c-1];assign av=av_link[r*P_COLS+c-1];
                assign af=af_link[r*P_COLS+c-1];assign al=al_link[r*P_COLS+c-1];assign at=at_link[r*P_COLS+c-1];
            end
            if(r==0)begin: top_edge
                assign bi=b_top[c*ELEM_W+:ELEM_W];assign bv=b_valid[c];
                assign bf=b_first[c];assign bl=b_last[c];assign bt=b_tag[c*TAG_W+:TAG_W];
            end else begin: from_north
                assign bi=b_link[(r-1)*P_COLS+c];assign bv=bv_link[(r-1)*P_COLS+c];
                assign bf=bf_link[(r-1)*P_COLS+c];assign bl=bl_link[(r-1)*P_COLS+c];assign bt=bt_link[(r-1)*P_COLS+c];
            end
            assign a_link[r*P_COLS+c]=ao;assign b_link[r*P_COLS+c]=bo;
            assign av_link[r*P_COLS+c]=avo;assign bv_link[r*P_COLS+c]=bvo;
            assign af_link[r*P_COLS+c]=afo;assign bf_link[r*P_COLS+c]=bfo;
            assign al_link[r*P_COLS+c]=alo;assign bl_link[r*P_COLS+c]=blo;
            assign at_link[r*P_COLS+c]=ato;assign bt_link[r*P_COLS+c]=bto;
            assign sums[(r*P_COLS+c)*ACC_W+:ACC_W]=accumulator;
            assign mac_flags[r*P_COLS+c]=av && bv;
            assign token_flags[r*P_COLS+c]=avo || bvo;
            always @(posedge clk or negedge rst_n)begin
                if(!rst_n)begin ao<=0;bo<=0;avo<=0;bvo<=0;afo<=0;bfo<=0;alo<=0;blo<=0;ato<=0;bto<=0;accumulator<=0;end
                else if(clear)begin ao<=0;bo<=0;avo<=0;bvo<=0;afo<=0;bfo<=0;alo<=0;blo<=0;ato<=0;bto<=0;accumulator<=0;end
                else if(enable)begin
                    ao<=ai;bo<=bi;avo<=av;bvo<=bv;
                    afo<=af;bfo<=bf;alo<=al;blo<=bl;ato<=at;bto<=bt;
                    if(av && bv)accumulator<=next_acc;
                end
            end
            if(ENABLE_TILE_PIPE)begin: pipelined_result
                reg [ACC_W-1:0] shadow;
                reg valid;
                reg [TAG_W-1:0] owner;
                assign shadow_data[(r*P_COLS+c)*ACC_W+:ACC_W]=shadow;
                assign shadow_valid[r*P_COLS+c]=valid;
                assign shadow_owner[(r*P_COLS+c)*TAG_W+:TAG_W]=owner;
                always @(posedge clk or negedge rst_n)begin
                    if(!rst_n)begin shadow<=0;valid<=0;owner<=0;end
                    else if(clear)begin shadow<=0;valid<=0;owner<=0;end
                    else if(enable && token_mode)begin
                        if(shadow_consume[r*P_COLS+c])valid<=0;
                        if(av && bv && al)begin
                            shadow<=next_acc;valid<=1;owner<=at;
                        end
                    end
                end
`ifndef SYNTHESIS
                always @(posedge clk)if(rst_n && !clear && enable && token_mode && av && bv)begin
                    if(at!==bt || af!==bf || al!==bl)
                        $fatal(1,"FAIL S2 token alignment row=%0d col=%0d",r,c);
                    if(al && valid && !shadow_consume[r*P_COLS+c])
                        $fatal(1,"FAIL S2 shadow overwrite row=%0d col=%0d old=%0d new=%0d",r,c,owner,at);
                end
`endif
            end else begin: scalar_result
                assign shadow_data[(r*P_COLS+c)*ACC_W+:ACC_W]={ACC_W{1'b0}};
                assign shadow_valid[r*P_COLS+c]=1'b0;
                assign shadow_owner[(r*P_COLS+c)*TAG_W+:TAG_W]={TAG_W{1'b0}};
            end
        end
    end endgenerate
endmodule
