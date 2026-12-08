module tb_perf_case; tb_interactive #(.CacheEnable(1),.DBypassP(0),.IBytesP(16384)) test();
    performance_monitor #(.CacheEnable(1),.IBypass(0),.DBypass(0),.StoreBuffer(1)) monitor();
endmodule
