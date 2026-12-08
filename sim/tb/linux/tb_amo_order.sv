// A1 aq/rl ordering against the real store buffer (Linux branch). CPU (AtomicA=1, SoC
// predictor/handoff parameters) + cache_frontend with the cpu_subsys settings (4-entry store
// buffer, PostedWriteHit, ClassifyBypass) + pango_exec_ram for [0x8000_0000,0x8000_1FE0);
// every other D address goes to a slow device model standing in for DDR/MMIO (blocking, like
// soc_cpu_axi_master). The backend port is the point where an access becomes visible outside
// the CPU, so each accepted backend access gets a sequence number and the ordering rules of
// tb/isa/amo_order.S are checked on those numbers.
`timescale 1ns/1ps
module tb_amo_order;
  import cpu_types_pkg::*;
  localparam logic [31:0] RamLimit = 32'h80001fe0;
  logic clk=0, rst=1;
  always #5 clk=~clk;
  GTP_GRS GRS_INST(.GRS_N(1'b1));
  wire iv, ir, iid, ov, orr, oid, dv, dr, dw, dov, dorr, de, fence, fence_ack, trapped;
  wire [31:0] ia, da, wd, rd, trap_cause;
  wire [63:0] idata;
  wire [1:0] ie, size;
  wire [3:0] mask;
  wire [2:0] owner, ro;
  wire retirement_t retired[2];
  wire drained;
  cpu #(.BootPc(32'h80000000), .TrapEntry(32'h80000100), .BtbEntries(64), .RasDepth(8),
      .LoadHandoff(1), .NormalRamBase(32'h80000000), .NormalRamLimit(RamLimit), .AtomicA(1), .FenceDrainOnly(1)) u_cpu (
      .clk_i(clk), .rst_i(rst), .quiesce_i(1'b0), .quiescent_o(),
      .i_req_valid_o(iv), .i_req_ready_i(ir), .i_req_addr_o(ia), .i_req_id_o(iid),
      .i_rsp_valid_i(ov), .i_rsp_ready_o(orr), .i_rsp_data_i(idata), .i_rsp_error_i(ie), .i_rsp_id_i(oid),
      .d_req_valid_o(dv), .d_req_ready_i(dr), .d_req_addr_o(da), .d_req_data_o(wd),
      .d_req_write_o(dw), .d_req_mask_o(mask), .d_req_size_o(size), .d_req_owner_o(owner),
      .d_rsp_valid_i(dov), .d_rsp_ready_o(dorr), .d_rsp_data_i(rd), .d_rsp_error_i(de), .d_rsp_owner_i(ro),
      .sync_o(fence), .sync_i(fence_ack), .d_drained_i(drained), .time_i(64'd0),
      .irq_software_i(1'b0), .irq_timer_i(1'b0), .irq_external_i(1'b0),
      .retire_o(retired), .trap_o(trapped), .trap_pc_o(), .trap_cause_o(trap_cause), .trap_tval_o());
  wire biv, bir, biid, bov, borr, boid, bdv, bdr, bdw, bdov, bdorr, bde, bfence, bfence_ack;
  wire [31:0] bia, bda, bwd, brd;
  wire [63:0] bidata;
  wire [1:0] bie;
  wire [3:0] bmask;
  wire [2:0] bowner, bro;
  cache_frontend #(.CACHE_ENABLE(1), .StoreBufferEntries(4), .IBytes(16384), .PostedWriteHit(1),
      .ClassifyBypass(1), .RamBase(32'h80000000), .RamLimit(RamLimit)) u_cache (
      .clk_i(clk), .rst_i(rst),
      .i_valid_i(iv), .i_ready_o(ir), .i_addr_i(ia), .i_id_i(iid),
      .i_valid_o(ov), .i_ready_i(orr), .i_data_o(idata), .i_error_o(ie), .i_id_o(oid),
      .d_valid_i(dv), .d_ready_o(dr), .d_addr_i(da), .d_data_i(wd), .d_write_i(dw),
      .d_mask_i(mask), .d_size_i(size), .d_owner_i(owner),
      .d_valid_o(dov), .d_ready_i(dorr), .d_data_o(rd), .d_error_o(de), .d_owner_o(ro),
      .sync_i(fence), .sync_o(fence_ack),
      .mi_valid_o(biv), .mi_ready_i(bir), .mi_addr_o(bia), .mi_id_o(biid),
      .mi_valid_i(bov), .mi_ready_o(borr), .mi_data_i(bidata), .mi_error_i(bie), .mi_id_i(boid),
      .md_valid_o(bdv), .md_ready_i(bdr), .md_addr_o(bda), .md_data_o(bwd), .md_write_o(bdw),
      .md_mask_o(bmask), .md_owner_o(bowner),
      .md_valid_i(bdov), .md_ready_o(bdorr), .md_data_i(brd), .md_error_i(bde), .md_owner_i(bro),
      .mem_sync_o(bfence), .mem_sync_i(bfence_ack), .drained_o(drained));
  // Backend split exactly as cpu_subsys: RAM natively, everything else to the device model.
  wire dev_select = !(bda >= 32'h80000000 && bda < RamLimit);
  wire ram_ready, ram_valid, ram_error;
  wire [31:0] ram_data;
  wire [2:0] ram_owner;
  logic dev_busy=0, dev_valid=0, dev_write=0;
  logic [31:0] dev_addr=0, dev_data=0;
  logic [2:0] dev_owner=0;
  integer dev_wait=0;
  logic [31:0] dev_mem [0:63];
  logic stall_q = 0, rstall_q = 0, stalls = 0;
  logic [31:0] lfsr = 32'h1;
  always @(negedge clk) if (stalls) begin
    lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
    stall_q = lfsr[2] && lfsr[7];
    rstall_q = lfsr[4] || lfsr[9];   // RAM responses (including posted-write acks) held back
  end
  wire ram_vis = ram_valid && !rstall_q;
  wire room = !(ram_valid || dev_valid) || ((ram_vis || dev_valid) && bdorr);
  wire dev_ready = !dev_busy && !dev_valid;
  assign bdr = !rst && !stall_q && room && (dev_select ? dev_ready : ram_ready);
  assign bdov = ram_vis || dev_valid;
  assign brd = dev_valid ? dev_data : ram_data;
  assign bde = dev_valid ? 1'b0 : ram_error;
  assign bro = dev_valid ? dev_owner : ram_owner;
  pango_exec_ram #(.Bytes(8192), .Base(32'h80000000), .InitLow("ram-low.hex"), .InitHigh("ram-high.hex")) u_ram (
      .clk_i(clk), .rst_i(rst), .i_valid_i(biv && !rst), .i_ready_o(bir), .i_addr_i(bia), .i_id_i(biid),
      .i_valid_o(bov), .i_ready_i(borr), .i_data_o(bidata), .i_error_o(bie), .i_id_o(boid),
      .d_valid_i(bdv && !rst && !stall_q && !dev_select && room), .d_ready_o(ram_ready),
      .d_addr_i(bda), .d_data_i(bwd), .d_write_i(bdw), .d_mask_i(bmask), .d_owner_i(bowner),
      .d_valid_o(ram_valid), .d_ready_i(bdorr && !rstall_q && !dev_valid), .d_data_o(ram_data), .d_error_o(ram_error), .d_owner_o(ram_owner),
      .sync_i(bfence), .sync_o(bfence_ack));
  always @(posedge clk) begin
    if (dev_valid && bdorr) dev_valid <= 0;
    if (bdv && bdr && dev_select) begin
      dev_busy <= 1; dev_wait <= 6; dev_addr <= bda; dev_write <= bdw; dev_owner <= bowner;
      if (bdw) for (int b = 0; b < 4; b++) if (bmask[b]) dev_mem[bda[7:2]][b*8 +: 8] <= bwd[b*8 +: 8];
    end else if (dev_busy) begin
      if (dev_wait > 1) dev_wait <= dev_wait - 1;
      else begin dev_busy <= 0; dev_valid <= 1; dev_data <= dev_write ? 0 : dev_mem[dev_addr[7:2]]; end
    end
  end
  // Backend visibility log: sequence number of the first read/write accepted for each word.
  integer checks = 0, seq = 0, reads[int], writes[int], last_write[int], done = 0;
  function automatic int rpos(input logic [31:0] a); return reads.exists(a) ? reads[a] : -1; endfunction
  function automatic int wpos(input logic [31:0] a); return last_write.exists(a) ? last_write[a] : -1; endfunction
  function automatic int fpos(input logic [31:0] a); return writes.exists(a) ? writes[a] : -1; endfunction
  task automatic check_order(input string what, input int x, input int y);
    if (x < 0 || y < 0 || !(x < y)) $fatal(1, "ORDER %s violated (%0d !< %0d)", what, x, y);
    $display("V2_ORDER ok %s (%0d < %0d)", what, x, y); checks++;
  endtask
  always @(posedge clk) if (!rst) begin
    if (trapped) $fatal(1, "unexpected trap cause %h", trap_cause);
    if (bdv && bdr) begin
      seq++;
      if (bdw) begin if (!writes.exists(bda)) writes[bda] = seq; last_write[bda] = seq; end
      else if (!reads.exists(bda)) reads[bda] = seq;
      $display("V2_BACKEND %0d %s %08h %08h", seq, bdw ? "W" : "R", bda, bwd);
      if (bdw && bda == 32'h80001ff0) begin
        if (bwd != 1) $fatal(1, "program signature %h", bwd);
        done = 1;
      end
    end
    if (done == 1) begin
      done = 2;
      // 1. release, RAM -> RAM: the earlier store reaches memory before the AMO.rl write.
      check_order("rl RAM store X1 before AMO.rl write Y1", wpos(32'h80001000), wpos(32'h80001100));
      check_order("rl RAM store X1 before AMO.rl read Y1", wpos(32'h80001000), rpos(32'h80001100));
      // 2. release, RAM store -> AMO.rl on device memory: the store drains before any device access.
      check_order("rl RAM store X2 before AMO.rl device read D1", wpos(32'h80001040), rpos(32'h90000000));
      check_order("rl device read D1 before device write D1", rpos(32'h90000000), wpos(32'h90000000));
      // 3. release, device store -> AMO.rl on RAM: the blocking device store completes first.
      check_order("rl device store D2 before AMO.rl read Y2", wpos(32'h90000004), rpos(32'h80001140));
      // 4. acquire, AMO.aq on device memory -> later load: the AMO completes first.
      check_order("aq device AMO write D3 before later load Z1", wpos(32'h90000008), rpos(32'h80001200));
      // 5. acquire, AMO.aq on RAM -> later RAM load of another word: the load may be performed
      //    while the AMO write is still buffered (single hart, no observer); report only.
      $display("V2_ORDER info aq RAM: Y3 write=%0d, Z2 read=%0d", wpos(32'h80001180), rpos(32'h80001240));
      // 7. release with a full store buffer: all four earlier stores reach memory before the
      //    AMO.rl read (d_drained_i wait) and therefore before its write.
      check_order("rl full SB: store X4 before AMO.rl write Y4", wpos(32'h80001300), wpos(32'h800011c0));
      check_order("rl full SB: store X7 before AMO.rl write Y4", wpos(32'h800013c0), wpos(32'h800011c0));
      check_order("rl full SB: store X7 before AMO.rl read Y4", wpos(32'h800013c0), rpos(32'h800011c0));
      // 8. aqrl with a full store buffer.
      check_order("aqrl full SB: store 0x15c0 before AMO.aqrl read", wpos(32'h800015c0), rpos(32'h80001600));
      // 9. SC.rl: every older store reaches memory before the SC write.
      check_order("SC.rl: store 0x1780 before SC.rl write", wpos(32'h80001780), wpos(32'h80001640));
      // 10. LR.aqrl: its read follows every older store.
      check_order("LR.aqrl: store 0x1880 before LR.aqrl read", wpos(32'h80001880), rpos(32'h800018c0));
      // 11. control: a plain AMO is not delayed (its read may overtake older buffered stores).
      $display("V2_ORDER info plain AMO full SB: last store write=%0d AMO read=%0d (no rl: not ordered)",
        wpos(32'h800019c0), rpos(32'h80001a00));
      // 12. FENCE (FenceDrainOnly): every older buffered store reaches memory before a later load of another word.
      check_order("FENCE: store 0x1b00 before later load 0x1c00", wpos(32'h80001b00), rpos(32'h80001c00));
      check_order("FENCE: store 0x1bc0 before later load 0x1c00", wpos(32'h80001bc0), rpos(32'h80001c00));
      // 6. same-word ordering through the buffer is always preserved.
      check_order("store X3 before AMO read X3 (same word)", fpos(32'h80001080), rpos(32'h80001080));
      $display("V2_PASS checks=%0d", checks);
      $finish;
    end
  end
  initial begin
    foreach (dev_mem[i]) dev_mem[i] = 0;
    stalls = $test$plusargs("stalls");
    if ($value$plusargs("seed=%d", lfsr)) begin end
    repeat (3) @(negedge clk); rst = 0;
  end
  initial begin #200000; $fatal(1, "timeout"); end
endmodule
