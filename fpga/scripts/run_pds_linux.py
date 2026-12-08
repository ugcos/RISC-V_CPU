"""Linux D3: PDS full flow for soc_linux_top. Never programs the FPGA.

python fpga/scripts/run_pds_linux.py <tag> --fw <dir with ram-low.hex, ram-high.hex>
Creates build/pds/linux-<UTC>-<tag>/ with copies of every input (CPU/SoC/Linux RTL, board reset, DDR IP, constraints,
firmware HEX), edits only the COPY of soc_linux_top.sv (CPU_INIT_* point at this run's firmware), writes linux.tcl,
runs pds_shell and records result.json (input SHA256, edit, argv, exit code, errors, completed stages).
Device: PG2L100H-6 FBG676 (the local board), same as AXI-B1 (fpga/scripts/run_pds_soc.py).
"""
import argparse
import datetime
import hashlib
import json
import os
import pathlib
import shutil
import subprocess

ROOT = pathlib.Path(__file__).resolve().parents[2]
PDS = pathlib.Path(os.environ.get("PDS_SHELL") or shutil.which("pds_shell") or "C:/app/pango/PDS_2025.2-ads/bin/pds_shell.exe")
CORE = ['cpu_types_pkg', 'alu', 'branch_predictor', 'cpu', 'csr_file', 'decoder', 'ex_operand_capture', 'fetch_unit',
        'issue_pairing', 'lsu', 'mmu_sv32', 'muldiv', 'operand_resolver', 'owner_pool', 'register_file', 'retire_prefix', 'wb_retirement']
CACHE = ['native_cache', 'pipelined_icache', 'cache_frontend_native', 'store_buffer', 'cache_frontend']
SOC = ['soc_cpu_axi_master', 'cpu_mem_router', 'cpu_subsys', 'soc_axi_fabric', 'soc_ctrl', 'soc_ddr_bridge', 'soc_ddr_arbiter']
LINUX = ['clint', 'uart16550_lite', 'linux_trace', 'soc_linux_domain', 'soc_linux_top']
DESIGN = ([f'rtl/core/{n}.sv' for n in CORE] + [f'rtl/cache/{n}.sv' for n in CACHE] +
          ['rtl/platform/pango_exec_ram.sv', 'rtl/platform/pango_clock100.sv'] +
          [f'rtl/soc/{n}.sv' for n in SOC] + [f'rtl/linux/{n}.sv' for n in LINUX] + ['npu/rtl/v21_board_reset.v'])
DDR_TOP = ["npu/ddr_ip/ddr3_100pro_v115.v", "npu/ddr_ip/ddr3_100pro_v115_ddrphy_top.v"]
# --npu: Linux + NPU + Ethernet SoC (docs/soc/linux_npu_eth_plan.md), top soc_linux_npu_top
NPU_DESIGN = (["rtl/soc/soc_axil_native.sv", "rtl/linux/soc_linux_npu_top.sv"] +
              [f"npu/rtl/{n}.v" for n in ("axi_dma", "npu_v32_scheduler", "v32_gemm_core", "v32_im2col_addr", "v32_local_dma",
                                          "v32_output_pipe", "v32_requant", "v33_operand_bank", "v1/npu_bank_ram", "v1/pe_int8",
                                          "v1/systolic_array", "v5/v5_fifo", "v5/v5_host_link", "v5/v5_layer_engine",
                                          "v5/v5_local_mem", "v5/v5_npu", "v5/v5_vec", "v5/v5_wdma", "v5/v5_soc_bridge",
                                          "v5/eth/ref_clock", "v5/eth/v5_async_fifo", "v5/eth/v5_eth_front", "v5/eth/v5_eth_rx",
                                          "v5/eth/v5_eth_tx", "v5/eth/v5_rgmii_io")])
# NPU files that test V5_LEAN get "`define V5_LEAN" prepended in the copy (as npu_v5_eth_top / AXI-B1 builds)
NPU_LEAN = ["npu/rtl/npu_v32_scheduler.v", "npu/rtl/v5/v5_local_mem.v", "npu/rtl/v5/v5_npu.v"]


def sha(p):
    return hashlib.sha256(pathlib.Path(p).read_bytes()).hexdigest()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("tag")
    ap.add_argument("--fw", default="firmware/boot_init")
    ap.add_argument("--ddr-ip-dir", default="npu/ddr_ip",
                    help="Pango DDR3 IP directory containing ddr3_100pro_v115.v, para.vh, and rtl/ (relative to repo root or absolute)")
    ap.add_argument("--timeout", type=int, default=10800)
    ap.add_argument("--mmu", action="store_true", help="Linux MMU: soc_linux_top MMU=1 (S privilege + Sv32)")
    ap.add_argument("--linebuf", action="store_true", help="DDR bridge one-line read buffer (DDR_LINEBUF=1)")
    ap.add_argument("--dcache-bytes", type=int, default=2048, help="D-cache capacity (DCACHE_BYTES, docs/linux/PERF_NEXT.md B1)")
    ap.add_argument("--icache-bytes", type=int, default=16384, help="I-cache capacity (ICACHE_BYTES, docs/linux/PERF_NEXT.md 4.3)")
    ap.add_argument("--pcf", help="extra device-level constraint file (def_inst_site, applied after dev_map), e.g. fpga/constraints/linux/soc_linux_i32k_apm.pcf")
    ap.add_argument("--burst", action="store_true", help="AXI INCR line bursts for cache fills (DDR_BURST=1, docs/linux/BURST_DESIGN.md)")
    ap.add_argument("--top-param", action="append", default=[], help="NAME=VALUE: set a top-level parameter in the copy")
    ap.add_argument("--npu", action="store_true", help="soc_linux_npu_top: Linux CPU + NPU + Ethernet (docs/soc/linux_npu_eth_plan.md)")
    ap.add_argument("--preset", choices=["full4"], help="apply exact verified parameters for the final full4 SoC bitstream")
    ap.add_argument("--stop-after", default="gen_bit_stream", help="last PDS action, e.g. synthesize for a resource checkpoint")
    ap.add_argument("--trace", help="debug trace (docs/linux/MMU_TRACE.md): TRACE=1 with cold-reset windows "
                    "'WIN_LO,WIN_HI,PC_LO,PC_HI' (hex); the firmware must be rvmon -DTRACE")
    a = ap.parse_args()
    if a.preset == "full4":
        a.mmu = True
        a.linebuf = True
        a.burst = True
        a.npu = True
        if a.dcache_bytes == 2048:
            a.dcache_bytes = 4096
        if a.icache_bytes == 16384:
            a.icache_bytes = 32768
        for kv in ("ETH_DIAG=0", "BTB_LUTRAM=1", "ICACHE_META_LUTRAM=1"):
            if not any(x.startswith(kv.split("=", 1)[0] + "=") for x in a.top_param):
                a.top_param.append(kv)
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    work = ROOT / "build/pds" / f"linux-{stamp}-{a.tag}"
    work.mkdir(parents=True)
    rec = {"tag": a.tag, "work": str(work), "device": "PG2L100H-6 FBG676", "inputs": {}, "edited": {}}
    design = []

    def take(rel, dst_rel=None):
        src = ROOT / rel
        dst = work / (dst_rel or rel)
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dst)
        rec["inputs"][rel] = sha(src)
        return dst

    ddr_dir = pathlib.Path(a.ddr_ip_dir)
    if not ddr_dir.is_absolute():
        ddr_dir = ROOT / ddr_dir
    if not (ddr_dir / "ddr3_100pro_v115.v").is_file():
        raise SystemExit(
            f"Missing Pango DDR3 IP at '{ddr_dir}'. Vendor DDR PHY sources are excluded from git; "
            "regenerate 'ddr3_100pro_v115' in Pango IP Compiler (PG2L100H-6 FBG676) into npu/ddr_ip/ "
            "or pass --ddr-ip-dir <path>."
        )
    for f in DESIGN + (NPU_DESIGN if a.npu else []):
        design.append(take(f))
    for n in ("ddr3_100pro_v115.v", "ddr3_100pro_v115_ddrphy_top.v", "para.vh"):
        src = ddr_dir / n
        dst = work / "npu/ddr_ip" / n
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dst)
        rec["inputs"][f"npu/ddr_ip/{n}"] = sha(src)
        if n.endswith(".v"):
            design.append(dst)
    if a.npu:
        for f in NPU_LEAN:
            dst = work / f
            dst.write_bytes(b"`define V5_LEAN\n" + dst.read_bytes())
            rec["edited"][f] = {"edit": "prepend `define V5_LEAN", "sha256": sha(dst)}
    for p in sorted((ddr_dir / "rtl").rglob("*")):
        if p.suffix in (".v", ".vp"):
            rel_ip = p.relative_to(ddr_dir).as_posix()
            dst = work / "npu/ddr_ip" / rel_ip
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(p, dst)
            rec["inputs"][f"npu/ddr_ip/{rel_ip}"] = sha(p)
            design.append(dst)
    fw = (ROOT / a.fw).resolve()
    (work / "firmware").mkdir()
    for n in ("ram-low.hex", "ram-high.hex"):
        shutil.copyfile(fw / n, work / "firmware" / n)
        rec["inputs"][f"{a.fw}/{n}"] = sha(fw / n)
    if (fw / "result.json").is_file():
        rec["firmware_result"] = json.loads((fw / "result.json").read_text())
    top_name = "soc_linux_npu_top" if a.npu else "soc_linux_top"
    top = work / f"rtl/linux/{top_name}.sv"
    t = top.read_text(encoding="utf-8")
    old = 'parameter CPU_INIT_LOW = "ram-low.hex", parameter CPU_INIT_HIGH = "ram-high.hex",'
    assert t.count(old) == 1
    fwdir = str(work / "firmware").replace("\\", "/")
    t = t.replace(old, f'parameter CPU_INIT_LOW = "{fwdir}/ram-low.hex", parameter CPU_INIT_HIGH = "{fwdir}/ram-high.hex",')
    edit = "CPU_INIT_* absolute"
    if a.mmu:
        old_mmu = "    parameter MMU = 0,"
        assert t.count(old_mmu) == 1
        t = t.replace(old_mmu, "    parameter MMU = 1,")
        edit += ", MMU = 1"
    if a.trace:
        w = [int(x, 16) for x in a.trace.split(",")]
        assert len(w) == 4
        old_tr = ("    parameter TRACE = 0,\n"
                  "    parameter [31:0] TRACE_WIN_LO = 32'h0, TRACE_WIN_HI = 32'h0, TRACE_PC_LO = 32'h0, TRACE_PC_HI = 32'h0\n")
        assert t.count(old_tr) == 1
        t = t.replace(old_tr, "    parameter TRACE = 1,\n    parameter [31:0] TRACE_WIN_LO = 32'h%08x, TRACE_WIN_HI = 32'h%08x, "
                      "TRACE_PC_LO = 32'h%08x, TRACE_PC_HI = 32'h%08x\n" % tuple(w))
        edit += ", TRACE = 1 (%s)" % a.trace
    if a.linebuf:
        old_lb = "    parameter DDR_LINEBUF = 0,"
        assert t.count(old_lb) == 1
        t = t.replace(old_lb, "    parameter DDR_LINEBUF = 1,")
        edit += ", DDR_LINEBUF = 1"
    if a.burst:
        old_bu = "    parameter DDR_BURST = 0, "
        assert t.count(old_bu) == 1
        t = t.replace(old_bu, "    parameter DDR_BURST = 1, ")
        edit += ", DDR_BURST = 1"
    if a.dcache_bytes != 2048:
        old_dc = "    parameter DCACHE_BYTES = 2048, "
        assert t.count(old_dc) == 1
        t = t.replace(old_dc, "    parameter DCACHE_BYTES = %d, " % a.dcache_bytes)
        edit += ", DCACHE_BYTES = %d" % a.dcache_bytes
    if a.icache_bytes != 16384:
        old_ic = "    parameter ICACHE_BYTES = 16384, "
        assert t.count(old_ic) == 1
        t = t.replace(old_ic, "    parameter ICACHE_BYTES = %d, " % a.icache_bytes)
        edit += ", ICACHE_BYTES = %d" % a.icache_bytes
    for kv in a.top_param:
        name, val = kv.split("=", 1)
        old_p = f"    parameter {name} = "
        assert t.count(old_p) == 1, f"top parameter {name} not found once"
        i = t.index(old_p) + len(old_p)
        j = t.index(",", i)
        t = t[:i] + val + t[j:]
        edit += f", {name} = {val}"
    rec["mmu"], rec["trace"], rec["linebuf"], rec["burst"] = a.mmu, a.trace, a.linebuf, a.burst
    top.write_text(t, encoding="utf-8", newline="\n")
    rec["edited"][f"rtl/linux/{top_name}.sv"] = {"edit": edit, "sha256": sha(top)}
    rec["npu"] = a.npu
    if a.pcf:
        # dev_map runs with override_pcf FALSE, so the pcf must carry the fdc-generated part for this exact fdc
        fdc_sha = hashlib.sha256((ROOT / "fpga/constraints/linux/soc_linux.fdc").read_bytes().replace(b"\r\n", b"\n")).hexdigest()
        assert ("# fdc-sha256 " + fdc_sha) in (ROOT / a.pcf).read_text(encoding="utf-8"), "pcf was generated from a different fdc"
    for c in ("fpga/constraints/linux/soc_linux.fdc", "npu/constraints/ddr3_100pro_v115.rcf") + ((a.pcf,) if a.pcf else ()) + \
            (("npu/constraints/pins_eth_rgmii.fdc",) if a.npu else ()):
        take(c, "constraints/" + pathlib.Path(c).name)
    W = lambda p: str(p).replace("\\", "/")
    tcl = ["set_arch -family Logos2 -device PG2L100H -speedgrade -6 -package FBG676"]
    tcl += [f"add_design {{{W(d)}}}" for d in design]
    tcl += ["set_option syn_tool ads",
            f"add_constraint {{{W(work / 'constraints/soc_linux.fdc')}}}",
            f"add_constraint {{{W(work / 'constraints/ddr3_100pro_v115.rcf')}}}",
            *([f"add_constraint {{{W(work / 'constraints/pins_eth_rgmii.fdc')}}}"] if a.npu else []),
            *([f"add_constraint {{{W(work / 'constraints' / pathlib.Path(a.pcf).name)}}}"] if a.pcf else []),
            f"set_option -options {{top_module {{{top_name}}} verilog_standard {{SystemVerilog}}}} [get_filesets design_1]",
            "save_project",
            "set_option -options { scbv {High Voltage}} [get_actions gen_bit_stream -of_objects [get_tasks pnr_1]]"]
    if a.pcf:
        tcl += ["set_option -options {override_pcf {false}} [get_actions dev_map -of_objects [get_tasks pnr_1]]", "save_project"]
    flow = (("syn_1", "compile"), ("syn_1", "synthesize"), ("pnr_1", "dev_map"), ("pnr_1", "place"),
            ("pnr_1", "route"), ("pnr_1", "route_optimize"), ("pnr_1", "report_timing"), ("pnr_1", "gen_bit_stream"))
    flow = flow[:[x[1] for x in flow].index(a.stop_after) + 1]
    rec["stop_after"] = a.stop_after
    for task, act in flow:
        tcl += [f"puts {{LNX_BEGIN_{act}}}", f"launch_tasks [get_tasks {{{task}}}] -to_action {act}",
                f"wait_on_tasks [get_tasks {{{task}}}] -to_action {act}", "save_project", f"puts {{LNX_END_{act}}}"]
    tcl += ["puts {LNX_FULL_FLOW_RETURNED}", "exit"]
    (work / "linux.tcl").write_text("\n".join(tcl) + "\n", encoding="utf-8", newline="\n")
    argv = [str(PDS), "-file", str(work / "linux.tcl")]
    with open(work / "flow.log", "w", encoding="utf-8", errors="replace") as f:
        p = subprocess.run(argv, cwd=work, stdout=f, stderr=subprocess.STDOUT, timeout=a.timeout)
    rec["argv"], rec["exit"] = argv, p.returncode
    log = (work / "flow.log").read_text(encoding="utf-8", errors="replace")
    rec["errors"] = [l for l in log.splitlines() if l.startswith("E: ")][:50]
    rec["stages_completed"] = [] if rec["errors"] else [s for s in ("compile", "synthesize", "dev_map", "place", "route",
                                                                   "route_optimize", "report_timing", "gen_bit_stream")
                                                        if f"LNX_END_{s}" in log]
    (work / "result.json").write_text(json.dumps(rec, indent=1), encoding="utf-8")
    print("exit", p.returncode, "errors", len(rec["errors"]), "stages", rec["stages_completed"], work)
    for e in rec["errors"][:8]:
        print(e)


if __name__ == "__main__":
    main()
