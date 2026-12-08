"""AXI-B1 PDS full flow for soc_top (D4 G6). Never programs the FPGA.

python fpga/scripts/run_pds_soc.py <tag> [--fw firmware/boot_init]
Creates build/pds/soc-b1-<UTC>-<tag>/ holding copies of every input (RTL, NPU RTL, DDR IP, constraints,
firmware HEX), applies the two build-time edits below to the COPIES only, writes soc.tcl, runs pds_shell
and records result.json (input SHA256 before/after edits, argv, exit code).
Build-time edits (sources in the repository stay untouched):
  * `define V5_LEAN prepended to the NPU files that test it (the NPU team's own PDS method,
    compress_result.md) and to soc_top.v;
  * soc_top.v CPU_INIT_LOW/HIGH defaults point at this run's firmware/ram-*.hex.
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

CPU_SYN = (
    ["rtl/core/cpu_types_pkg.sv"]
    + [f"rtl/core/{m}.sv" for m in (
        "alu", "branch_predictor", "cpu", "csr_file", "decoder", "ex_operand_capture", "fetch_unit",
        "issue_pairing", "lsu", "mmu_sv32", "muldiv", "operand_resolver", "owner_pool", "register_file",
        "retire_prefix", "wb_retirement")]
    + [f"rtl/cache/{m}.sv" for m in (
        "native_cache", "pipelined_icache", "cache_frontend_native", "store_buffer", "cache_frontend")]
    + ["rtl/platform/pango_exec_ram.sv", "rtl/platform/uart_tx.sv", "rtl/platform/pango_clock100.sv"]
    + [f"rtl/interactive/{m}.sv" for m in (
        "bench_control", "bench_io", "board_keys", "dashboard_video", "snapshot_cdc", "ui_clock")]
    + ["rtl/interactive/reference/hdmi_tx_init.sv", "rtl/interactive/reference/iic_dri.v",
       "rtl/interactive/reference/pg100_ms7210_ctl.v"]
)
SOC_SYN = [f"rtl/soc/{m}.sv" for m in (
    "soc_cpu_axi_master", "soc_axi_fabric", "soc_axil_native", "soc_ctrl", "soc_ddr_bridge",
    "soc_ddr_arbiter", "cpu_mem_router", "cpu_subsys", "soc_cpu_domain")]
NPU_SYN = [
    "npu/rtl/v5/v5_soc_bridge.v", "rtl/soc/soc_top.v", "npu/rtl/v21_board_reset.v",
    "npu/rtl/v5/v5_uart.v", "npu/rtl/v5/v5_host_link.v", "npu/rtl/v5/v5_wdma.v",
    "npu/rtl/v5/v5_fifo.v", "npu/rtl/v5/v5_npu.v", "npu/rtl/v5/v5_layer_engine.v",
    "npu/rtl/v5/v5_local_mem.v", "npu/rtl/v5/v5_vec.v", "npu/rtl/v5/v5_ddr_bench.v",
    "npu/rtl/v32_gemm_core.v", "npu/rtl/v32_local_dma.v", "npu/rtl/v32_output_pipe.v",
    "npu/rtl/v32_requant.v", "npu/rtl/v32_im2col_addr.v", "npu/rtl/v33_operand_bank.v",
    "npu/rtl/axi_dma.v", "npu/rtl/v1/npu_bank_ram.v", "npu/rtl/v1/pe_int8.v",
    "npu/rtl/v1/systolic_array.v", "npu/rtl/npu_v32_scheduler.v",
]


def sha(p):
    return hashlib.sha256(pathlib.Path(p).read_bytes()).hexdigest()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("tag")
    ap.add_argument("--fw", default="firmware/boot_init")
    ap.add_argument("--ddr-ip-dir", default="npu/ddr_ip",
                    help="Pango DDR3 IP directory containing ddr3_100pro_v115.v, para.vh, and rtl/")
    ap.add_argument("--timeout", type=int, default=10800)
    a = ap.parse_args()
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    work = ROOT / "build/pds" / f"soc-b1-{stamp}-{a.tag}"
    work.mkdir(parents=True)
    rec = {"tag": a.tag, "work": str(work), "inputs": {}, "edited": {}}
    design = []

    def take(rel, dst_rel=None, lean=False):
        src = ROOT / rel
        dst = work / (dst_rel or rel)
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dst)
        rec["inputs"][rel] = sha(src)
        if lean:
            dst.write_bytes(b"`define V5_LEAN\n" + dst.read_bytes())
            rec["edited"][rel] = {"edit": "prepend `define V5_LEAN", "sha256": sha(dst)}
        return dst

    ddr_dir = pathlib.Path(a.ddr_ip_dir)
    if not ddr_dir.is_absolute():
        ddr_dir = ROOT / ddr_dir
    if not (ddr_dir / "ddr3_100pro_v115.v").is_file():
        raise SystemExit(
            f"Missing Pango DDR3 IP at '{ddr_dir}'. Regenerate 'ddr3_100pro_v115' in Pango IP Compiler "
            "into npu/ddr_ip/ or pass --ddr-ip-dir <path>."
        )
    for f in CPU_SYN + SOC_SYN:
        design.append(take(f))
    for f in NPU_SYN:
        lean = f.startswith("npu/") and b"V5_LEAN" in (ROOT / f).read_bytes()
        design.append(take(f, lean=lean))
    for n in ("ddr3_100pro_v115.v", "ddr3_100pro_v115_ddrphy_top.v", "para.vh"):
        src = ddr_dir / n
        dst = work / "npu/ddr_ip" / n
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dst)
        rec["inputs"][f"npu/ddr_ip/{n}"] = sha(src)
        if n.endswith(".v"):
            design.append(dst)
    take("rtl/interactive/font5x7.svh", "font5x7.svh")         # dashboard_video include (project root, as T081)
    for p in sorted((ddr_dir / "rtl").rglob("*")):
        if p.suffix in (".v", ".vp"):
            rel_ip = p.relative_to(ddr_dir).as_posix()
            dst = work / "npu/ddr_ip" / rel_ip
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(p, dst)
            rec["inputs"][f"npu/ddr_ip/{rel_ip}"] = sha(p)
            design.append(dst)
    fw = ROOT / a.fw
    (work / "firmware").mkdir()
    for n in ("ram-low.hex", "ram-high.hex"):
        shutil.copyfile(fw / n, work / "firmware" / n)
        rec["inputs"][f"{a.fw}/{n}"] = sha(fw / n)
    if (fw / "result.json").is_file():
        rec["firmware_result"] = json.loads((fw / "result.json").read_text())
    top = work / "rtl/soc/soc_top.v"
    t = top.read_text(encoding="utf-8")
    old = 'parameter CPU_INIT_LOW="ram-low.hex", parameter CPU_INIT_HIGH="ram-high.hex",'
    assert t.count(old) == 1
    fwdir = str(work / "firmware").replace("\\", "/")
    t = "`define V5_LEAN\n" + t.replace(old, f'parameter CPU_INIT_LOW="{fwdir}/ram-low.hex", '
                                             f'parameter CPU_INIT_HIGH="{fwdir}/ram-high.hex",')
    top.write_text(t, encoding="utf-8", newline="\n")
    rec["edited"]["rtl/soc/soc_top.v"] = {"edit": "prepend `define V5_LEAN; CPU_INIT_* absolute", "sha256": sha(top)}
    for c in ("fpga/constraints/soc/soc_b1.fdc", "npu/constraints/ddr3_100pro_v115.rcf"):
        take(c, "constraints/" + pathlib.Path(c).name)
    W = lambda p: str(p).replace("\\", "/")
    tcl = ["set_arch -family Logos2 -device PG2L100H -speedgrade -6 -package FBG676"]
    tcl += [f"add_design {{{W(d)}}}" for d in design]
    tcl += ["set_option syn_tool ads",
            f"add_constraint {{{W(work / 'constraints/soc_b1.fdc')}}}",
            f"add_constraint {{{W(work / 'constraints/ddr3_100pro_v115.rcf')}}}",
            "set_option -options {top_module {soc_top} verilog_standard {SystemVerilog}} [get_filesets design_1]",
            "save_project",
            "set_option -options { scbv {High Voltage}} [get_actions gen_bit_stream -of_objects [get_tasks pnr_1]]"]
    for task, act in (("syn_1", "compile"), ("syn_1", "synthesize"), ("pnr_1", "dev_map"), ("pnr_1", "place"),
                      ("pnr_1", "route"), ("pnr_1", "route_optimize"), ("pnr_1", "report_timing"),
                      ("pnr_1", "gen_bit_stream")):
        tcl += [f"puts {{SOC_BEGIN_{act}}}", f"launch_tasks [get_tasks {{{task}}}] -to_action {act}",
                f"wait_on_tasks [get_tasks {{{task}}}] -to_action {act}", "save_project", f"puts {{SOC_END_{act}}}"]
    tcl += ["puts {SOC_FULL_FLOW_RETURNED}", "exit"]
    (work / "soc.tcl").write_text("\n".join(tcl) + "\n", encoding="utf-8", newline="\n")
    argv = [str(PDS), "-file", str(work / "soc.tcl")]
    with open(work / "flow.log", "w", encoding="utf-8", errors="replace") as f:
        p = subprocess.run(argv, cwd=work, stdout=f, stderr=subprocess.STDOUT, timeout=a.timeout)
    rec["argv"], rec["exit"] = argv, p.returncode
    log = (work / "flow.log").read_text(encoding="utf-8", errors="replace")
    rec["errors"] = [l for l in log.splitlines() if l.startswith("E: ")][:50]
    rec["stages_completed"] = [] if rec["errors"] else [s for s in ("compile", "synthesize", "dev_map", "place", "route", "route_optimize",
                                           "report_timing", "gen_bit_stream") if f"SOC_END_{s}" in log]
    (work / "result.json").write_text(json.dumps(rec, indent=1), encoding="utf-8")
    print("exit", p.returncode, "errors", len(rec["errors"]), "stages", rec["stages_completed"], work)
    for e in rec["errors"][:8]:
        print(e)


if __name__ == "__main__":
    main()
