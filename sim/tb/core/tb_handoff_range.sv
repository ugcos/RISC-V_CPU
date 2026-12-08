// I32K timing (docs/linux/PERF_I32K.md): the load-handoff upper-bound test in cpu.sv was rewritten from
// address+size<=Limit to address<Limit. This TB evaluates the old and new handoff_range expressions side by
// side for every funct3 over the address windows around Base/Limit (and the 32-bit wrap), for each limit used
// by an instance (0x80007fe0 SoC/board/interactive, 0x80001fe0 tb_cpu_cache), plus random addresses.
module tb_handoff_range;
  function automatic bit old_range(input logic [31:0] base, limit, a, input logic [2:0] f3);
    logic [32:0] e; bit al;
    e = {1'b0, a} + (33'd1 << f3[1:0]);
    al = (f3[1:0] == 0) || (f3[1:0] == 1 && !a[0]) || (f3[1:0] == 2 && a[1:0] == 0);
    return base < limit && a >= base && e <= {1'b0, limit} && al;
  endfunction
  function automatic bit new_range(input logic [31:0] base, limit, a, input logic [2:0] f3);
    bit al;
    al = (f3[1:0] == 0) || (f3[1:0] == 1 && !a[0]) || (f3[1:0] == 2 && a[1:0] == 0);
    return base < limit && a >= base && a < limit && al;
  endfunction
  logic [31:0] limits [2] = '{32'h80007fe0, 32'h80001fe0};
  longint unsigned checked = 0, in_range = 0, errors = 0;
  task automatic check(input logic [31:0] base, limit, a);
    for (int f = 0; f < 8; f++) begin
      bit o, n;
      o = old_range(base, limit, a, f[2:0]);
      n = new_range(base, limit, a, f[2:0]);
      checked++;
      if (o) in_range++;
      if (o !== n) begin
        errors++;
        if (errors <= 10) $display("MISMATCH limit=%08x addr=%08x f3=%0d old=%0b new=%0b", limit, a, f, o, n);
      end
    end
  endtask
  initial begin
    foreach (limits[l]) begin
      automatic logic [31:0] base = 32'h80000000, lim = limits[l];
      for (int d = -4096; d <= 4096; d++) begin
        check(base, lim, lim + d);
        check(base, lim, base + d);
        check(base, lim, 32'h0 + d);
      end
      for (int r = 0; r < 200000; r++) check(base, lim, $urandom);
    end
    $display("HANDOFF_RANGE checked=%0d in_range=%0d errors=%0d", checked, in_range, errors);
    if (errors == 0 && in_range != 0) $display("HANDOFF_RANGE PASS"); else $display("HANDOFF_RANGE FAIL");
    $finish;
  end
endmodule
