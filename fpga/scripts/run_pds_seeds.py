"""Multi-seed place & route on a copy of a finished run_pds_linux.py build. Never programs the FPGA.

python fpga/scripts/run_pds_seeds.py <src build/pds dir> <tag> --seed 1 --times 3
Copies <src> to build/pds/linux-<UTC>-<tag>/ (the source build is only read), checks that every input recorded in
<src>/result.json still has the same SHA256 in this tree, keeps synthesis and dev_map (same netlist, constraints and
APM pcf), sets the PDS multi-seed options on pnr_1 (UG990004 4.95: gplace_seed / gplace_times / seed_step /
saved_outcome / generate_bitstream; no -filter, no pick-first: every seed is kept and judged by the caller) and runs
place .. gen_bit_stream. Records result.json (source build, input check, options, argv, exit, errors).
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


def sha(p):
    return hashlib.sha256(pathlib.Path(p).read_bytes()).hexdigest()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("src")
    ap.add_argument("tag")
    ap.add_argument("--seed", type=int, required=True, help="gplace_seed (first seed)")
    ap.add_argument("--times", type=int, default=3, help="gplace_times (number of seeds)")
    ap.add_argument("--timeout", type=int, default=21600)
    a = ap.parse_args()
    src = (ROOT / a.src).resolve()
    srec = json.loads((src / "result.json").read_text(encoding="utf-8"))
    assert srec.get("exit") == 0 and not srec.get("errors"), "source build did not complete"
    changed = [k for k, v in srec["inputs"].items() if sha(ROOT / k) != v]
    assert not changed, f"inputs changed since the source build: {changed}"
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    work = ROOT / "build/pds" / f"linux-{stamp}-{a.tag}"
    shutil.copytree(src, work)
    (work / "result.json").rename(work / "result_source.json")
    rec = {"tag": a.tag, "work": str(work), "source_build": str(src), "source_result_sha256": sha(src / "result.json"),
           "inputs_checked": len(srec["inputs"]), "inputs": srec["inputs"], "edited": srec.get("edited"),
           "options": {"gplace_seed": a.seed, "gplace_times": a.times, "seed_step": 1, "saved_outcome": a.times,
                       "parallel": 1, "generate_bitstream": True}}
    W = lambda p: str(p).replace("\\", "/")
    o = rec["options"]
    tcl = [f"open_project {{{W(work / 'linux.pds')}}}",
           "set_option -options {gplace_seed {%d} gplace_times {%d} seed_step {1} saved_outcome {%d} parallel {1} "
           "generate_bitstream {true}} [get_tasks pnr_1]" % (o["gplace_seed"], o["gplace_times"], o["saved_outcome"]),
           "save_project"]
    # In multi-seed mode place/route/route_optimize run as one 'pnr' action, already done in the copied project:
    # the flow command with -force_to_run (UG990004 4.95) reruns it in this copy only.
    # Task options alone are not used by the flow command (2026-10-29: checksums identical to the seed-0 build), so the
    # multi-seed options also go on the pnr command line.
    tcl += ["puts {LNX_BEGIN_pnr}",
            "pnr -force_to_run -gplace_seed %d -gplace_times %d -seed_step 1 -saved_outcome %d -parallel 1 "
            "-generate_bitstream true" % (o["gplace_seed"], o["gplace_times"], o["saved_outcome"]),
            "save_project", "puts {LNX_END_pnr}"]
    tcl += ["puts {LNX_FULL_FLOW_RETURNED}", "exit"]
    (work / "seeds.tcl").write_text("\n".join(tcl) + "\n", encoding="utf-8", newline="\n")
    argv = [str(PDS), "-file", str(work / "seeds.tcl")]
    with open(work / "seeds.log", "w", encoding="utf-8", errors="replace") as f:
        p = subprocess.run(argv, cwd=work, stdout=f, stderr=subprocess.STDOUT, timeout=a.timeout)
    rec["argv"], rec["exit"] = argv, p.returncode
    log = (work / "seeds.log").read_text(encoding="utf-8", errors="replace")
    rec["errors"] = [l for l in log.splitlines() if l.startswith("E: ")][:50]
    rec["stages_completed"] = [s for s in ("pnr",)
                               if f"LNX_END_{s}" in log]
    (work / "result.json").write_text(json.dumps(rec, indent=1), encoding="utf-8")
    print("exit", p.returncode, "errors", len(rec["errors"]), "stages", rec["stages_completed"], work)


if __name__ == "__main__":
    main()
