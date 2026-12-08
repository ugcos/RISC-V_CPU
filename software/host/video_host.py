"""V5 video host: MP4 -> per-frame letterbox + INT8 (q = pixel >> 1) -> board -> 9 INT8 heads -> decode/NMS -> boxes.

Shows three numbers on every frame (and in the log / JSON, kept apart):
  NPU        = 93.75 MHz / NPU cycle counter of that frame (board-internal, RTL count / configured clock)
  Throughput = frames finished / wall-clock seconds over the last 10 frames (with --overlap the stages of
               consecutive frames run at the same time, so this can exceed 1 / latency)
  Latency    = one frame from preprocessing start to boxes drawn (its inverse is the per-frame E2E rate)
Per-stage timing (preprocess, upload, NPU start..DONE, perf read, readback, decode, draw) with mean / p50 /
p90 / p99 / max, round trips and retries per stage go to the JSON (--timing-out for a separate file).
Transports (replaceable, same interface infer(q) -> (heads, cycles)):
  serial   board over UART (v5proto, yolo_host.Link)                       -- now
  udp      the same v5proto frames over UDP (A-version bitstream npu_v5_eth_top; yolo_host.Link 'udp:IP:PORT',
           one request per datagram, 1440-byte chunks, retries). --window W keeps W WRITE/READ datagrams in
           flight (W <= 4: the board RX FIFO is 8 KiB). Upload cannot overlap NPU compute: the board answers
           WRITE/READ with "busy" while the NPU runs (v5_host_link ddr_busy), so --overlap only overlaps the PC
           side (preprocess of the next frame, decode/draw of the previous one) with the link.
  udpraw   same as udp, requests sent as whole Ethernet frames through Npcap (test PC with the I219-V checksum
           offload defect; --raw-dev / --raw-src-mac must match that PC)
  pc       PC integer reference (int_ref.py, numpy); bit-identical to what the board must produce, no cycles
Modes:
  live     every frame goes through the transport and is shown/written as soon as it is done
  sampled  "sampled replay": only every N-th frame is inferred; afterwards the whole video is replayed at its
           own frame rate with the boxes of the latest inferred frame held, and the corner reads
           "SAMPLED REPLAY 1/N - not real time" (UART is ~0.1-0.2 frames/s, so this is the watchable mode)

  python video_host.py --port COM5 --video in.mp4 [--pack net_pack_320] [--mode sampled --every 30]
                       [--out out.mp4] [--no-show] [--netload] [--max-frames 100]
  python video_host.py --transport pc --video in.mp4 --mode sampled --every 15 --out out.mp4 --no-show
  python video_host.py --transport udp --udp 192.168.1.11:5005 --video in.mp4 --pack net_pack_320 --netload
  python video_host.py --transport udp --video in.mp4 --pack net_pack_320 --window 4 --overlap --no-show
Per-layer perf counters are not read per frame unless --perf (139 layers x 8 registers = 1112 round trips).
Needs numpy + opencv-python (+ pyserial for serial). The board must have run `yolo_host.py netload` with the
same pack (or pass --netload).
"""
from __future__ import annotations

import argparse
import json
import sys
import time
from collections import deque
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import yolo_host as Y   # noqa: E402  (Link, load_net, run_frame, read_view, pack_size, F_CLK, _host_api)


# ------------------------------------------------------------------ transports
class Transport:
    """infer(q) -> (heads: {name: int8 HWC}, cycles: int | None).  q: int8 [S/2][S/2][12] HWC."""
    name = "abstract"

    def infer(self, q: np.ndarray):
        raise NotImplementedError

    def close(self):
        pass


class BoardTransport(Transport):
    """Board over any byte link that looks like pyserial (write/read/reset_input_buffer/timeout)."""
    name = "serial"

    def __init__(self, link: "Y.Link", pack: Path, net: dict, head_shapes: dict, timeout: float = 60,
                 perf: bool = False):
        self.L, self.pack, self.net, self.shapes, self.timeout, self.perf = link, pack, net, head_shapes, timeout, perf
        self.seg = {}

    def netload(self):
        Y.cmd_netload(self.L, argparse.Namespace(pack=str(self.pack)))

    def _mark(self, name, t0, r0, x0):
        st = self.L.stats
        self.seg[name] = time.perf_counter() - t0
        self.seg[name + "_rt"] = st["requests"] - r0
        self.seg[name + "_retries"] = st["retries"] - x0
        return time.perf_counter(), st["requests"], st["retries"]

    def infer(self, q):
        """Same requests as yolo_host.run_frame + read_view, timed per stage (self.seg)."""
        L, net, st = self.L, self.net, self.L.stats
        self.seg = {}
        c = (time.perf_counter(), st["requests"], st["retries"])
        L.write(net["views"][net["input"]]["base"], q.tobytes())
        c = self._mark("upload", *c)
        L.reg_wr(Y.R_NPU_DESC, 0x00100000); L.reg_wr(Y.R_NPU_FIRST, 0); L.reg_wr(Y.R_NPU_STOP, net["last_layer"])
        L.reg_wr(Y.R_NPU_CTRL, 1)
        t0 = time.time()
        while True:
            sv = L.reg_rd(Y.R_NPU_STATUS)
            if sv & 2:
                break
            if time.time() - t0 > self.timeout:
                raise RuntimeError(f"NPU timeout after {self.timeout} s")
        cyc = L.reg_rd(Y.R_NPU_CYC)
        c = self._mark("npu", *c)                       # CTRL start .. DONE seen (+ cycle register)
        if self.perf:
            [L.reg_rd(0x1000 + ((j * 8 + w) * 4)) for j in range(net["last_layer"] + 1) for w in range(len(Y.PERF_KEYS))]
        c = self._mark("perf", *c)
        err = (sv >> 8) & 0xFF
        if err:
            raise RuntimeError(f"NPU ERROR {err:#04x}")
        heads = {h: Y.read_view(L, net["views"][h]).reshape(self.shapes[h]) for h in net["heads"]}
        self._mark("readback", *c)
        return heads, cyc


class PcTransport(Transport):
    """PC integer reference (int_ref.py): the bytes the board must produce; no NPU cycle counter."""
    name = "pc"

    def __init__(self, size: int):
        import int_ref
        self.ir = int_ref.IntRef(size)

    def infer(self, q):
        return self.ir.heads(q), None


# ------------------------------------------------------------------ drawing
def draw(frame, dets, lines, corner=None):
    import cv2
    out = frame.copy()
    for d in dets:
        x1, y1, x2, y2 = [int(round(v)) for v in d["clipped_xyxy"]]
        col = Y._palette(d["class_index"])
        cv2.rectangle(out, (x1, y1), (x2, y2), col, 2)
        lab = f"{d['class_name']} {d['score']:.2f}"
        (tw, th), _ = cv2.getTextSize(lab, cv2.FONT_HERSHEY_SIMPLEX, 0.5, 1)
        ty = max(th + 4, y1)
        cv2.rectangle(out, (x1, ty - th - 4), (x1 + tw + 4, ty), col, -1)
        cv2.putText(out, lab, (x1 + 2, ty - 3), cv2.FONT_HERSHEY_SIMPLEX, 0.5, (0, 0, 0), 1, cv2.LINE_AA)
    y = 8
    for t in lines:
        (tw, th), _ = cv2.getTextSize(t, cv2.FONT_HERSHEY_SIMPLEX, 0.6, 2)
        cv2.rectangle(out, (6, y), (14 + tw, y + th + 10), (0, 0, 0), -1)
        cv2.putText(out, t, (10, y + th + 4), cv2.FONT_HERSHEY_SIMPLEX, 0.6, (255, 255, 255), 2, cv2.LINE_AA)
        y += th + 14
    if corner:
        (tw, th), _ = cv2.getTextSize(corner, cv2.FONT_HERSHEY_SIMPLEX, 0.6, 2)
        x0, y0 = out.shape[1] - tw - 16, out.shape[0] - th - 16
        cv2.rectangle(out, (x0 - 6, y0 - 6), (out.shape[1] - 6, out.shape[0] - 6), (0, 0, 160), -1)
        cv2.putText(out, corner, (x0, y0 + th), cv2.FONT_HERSHEY_SIMPLEX, 0.6, (255, 255, 255), 2, cv2.LINE_AA)
    return out


def fps_lines(cycles, thr_fps, lat_s, size, transport):
    npu = (f"NPU {Y.F_CLK / cycles:.2f} fps ({cycles / Y.F_CLK * 1e3:.1f} ms, {cycles:,} cyc @93.75MHz)"
           if cycles else "NPU fps: n/a (PC reference transport)")
    thr_display = thr_fps if thr_fps is not None and thr_fps >= 0 else None
    e2e_display = 1.0 / lat_s if lat_s is not None and lat_s > 0 else None
    lat_display = lat_s * 1000.0 if lat_s is not None and lat_s > 0 else None
    thr = (f"Throughput {thr_display:.2f} fps ({transport}, {size}x{size})"
           if thr_display is not None else f"Throughput: measuring ({transport})")
    lat = (f"Latency {lat_display:.0f} ms/frame (E2E {e2e_display:.2f} fps)"
           if e2e_display is not None else "Latency: measuring")
    return [npu, thr, lat]


def pct(v):
    if not v:
        return None
    a = np.asarray(v, float) * 1e3
    return {"mean_ms": round(float(a.mean()), 2), "p50_ms": round(float(np.percentile(a, 50)), 2),
            "p90_ms": round(float(np.percentile(a, 90)), 2), "p99_ms": round(float(np.percentile(a, 99)), 2),
            "max_ms": round(float(a.max()), 2), "n": int(a.size)}


# ------------------------------------------------------------------ main loop
def run(args, transport: Transport, hm):
    import cv2, queue, threading
    cap = cv2.VideoCapture(str(args.video))
    if not cap.isOpened():
        raise SystemExit(f"cannot open video {args.video}")
    vfps = cap.get(cv2.CAP_PROP_FPS) or 25.0
    nframes = int(cap.get(cv2.CAP_PROP_FRAME_COUNT)) or 0
    writer = None
    every = max(1, args.every) if args.mode == "sampled" else 1
    corner = f"SAMPLED REPLAY 1/{every} - not real time" if args.mode == "sampled" else None
    stats = {"frames_read": 0, "frames_inferred": 0, "transport": transport.name, "mode": args.mode, "every": every,
             "video_fps": vfps, "size": hm.size, "overlap": bool(args.overlap),
             "window": getattr(getattr(transport, "L", None), "window", None), "perf_per_frame": bool(args.perf)}
    seg = {k: [] for k in ("pre", "upload", "npu", "perf", "readback", "post", "draw", "latency")}
    rts = {k: [] for k in ("upload", "npu", "perf", "readback")}
    retries = {k: 0 for k in rts}
    cycles = []
    done_times = deque(maxlen=10)
    last = {"dets": [], "cycles": None}
    results = []                      # sampled mode: (frame index, dets, cycles, throughput) for the replay pass
    shown_ok = not args.no_show
    stop = threading.Event()

    def emit(frame, lines):
        nonlocal writer, shown_ok
        img = draw(frame, last["dets"], lines, corner)
        if args.out:
            if writer is None:
                writer = cv2.VideoWriter(str(args.out), cv2.VideoWriter_fourcc(*"mp4v"), vfps, (img.shape[1], img.shape[0]))
            writer.write(img)
        if shown_ok:
            try:
                cv2.imshow("V5 YOLOX-Nano INT8 NPU", img)
                if cv2.waitKey(1) & 0xFF in (27, ord("q")):
                    return False
            except cv2.error:
                shown_ok = False          # headless OpenCV build
        return True

    def frames():                     # (k, frame, pre, t_start) for every frame to infer
        k = -1
        while not stop.is_set():
            ok, frame = cap.read()
            if not ok or (args.max_frames and stats["frames_read"] >= args.max_frames):
                return
            k += 1
            stats["frames_read"] += 1
            if k % every:
                continue
            t0 = time.perf_counter()
            pre = hm.preprocess(frame)                               # letterbox + Focus + >> 1 (INT8)
            seg["pre"].append(time.perf_counter() - t0)
            yield k, frame, pre, t0

    def finish(k, frame, pre, t0, heads, cyc):
        t1 = time.perf_counter()
        dets = [d for d in hm.postprocess(heads, pre.meta) if d["score"] >= args.thr]
        t2 = time.perf_counter()
        seg["post"].append(t2 - t1)
        last.update(dets=dets, cycles=cyc)
        done_times.append(time.perf_counter())
        thr = (len(done_times) - 1) / (done_times[-1] - done_times[0]) if len(done_times) > 1 else None
        lat = (seg["latency"][-1] if seg["latency"] else None)
        ok = True
        if args.mode == "live":
            ok = emit(frame, fps_lines(cyc, thr, lat, hm.size, transport.name))
        else:
            results.append((k, dets, cyc, thr))
        seg["draw"].append(time.perf_counter() - t2)
        seg["latency"].append(time.perf_counter() - t0)
        stats["frames_inferred"] += 1
        print(f"frame {k}: {len(dets)} boxes, NPU {('%d cyc' % cyc) if cyc else 'n/a'}, "
              f"latency {seg['latency'][-1] * 1e3:.0f} ms", flush=True)
        return ok

    def infer(q):
        heads, cyc = transport.infer(q)
        sg = getattr(transport, "seg", {})
        for k in rts:
            if k in sg:
                seg[k].append(sg[k]); rts[k].append(sg[k + "_rt"]); retries[k] += sg[k + "_retries"]
        if cyc:
            cycles.append(cyc)
        return heads, cyc

    t_start = time.perf_counter()
    if not args.overlap:
        for k, frame, pre, t0 in frames():
            heads, cyc = infer(pre.q)
            if not finish(k, frame, pre, t0, heads, cyc):
                break
    else:                             # 3 stages: [read+preprocess] -> [link: infer] -> [decode+draw], FIFO order
        q_in, q_out, err = queue.Queue(maxsize=2), queue.Queue(maxsize=2), []

        def producer():
            try:
                for item in frames():
                    q_in.put(item)
            except Exception as e:      # noqa: BLE001
                err.append(e)
            q_in.put(None)

        def consumer():
            try:
                while True:
                    item = q_out.get()
                    if item is None:
                        return
                    if not finish(*item):
                        stop.set()
            except Exception as e:      # noqa: BLE001
                err.append(e); stop.set()

        tp, tc = threading.Thread(target=producer, daemon=True), threading.Thread(target=consumer, daemon=True)
        tp.start(); tc.start()
        try:
            while True:
                item = q_in.get()
                if item is None or stop.is_set():
                    break
                k, frame, pre, t0 = item
                heads, cyc = infer(pre.q)
                q_out.put((k, frame, pre, t0, heads, cyc))
        finally:
            stop.set()
            q_out.put(None); tc.join()
            while tp.is_alive():
                try:
                    q_in.get(timeout=0.1)
                except queue.Empty:
                    pass
            tp.join()
        if err:
            raise err[0]
    wall_infer = time.perf_counter() - t_start
    cap.release()
    if args.mode == "sampled" and results:                         # replay pass at the video frame rate
        cap = cv2.VideoCapture(str(args.video))
        idx, k = 0, -1
        thr_all = stats["frames_inferred"] / wall_infer
        lat_all = float(np.mean(seg["latency"]))
        while True:
            ok, frame = cap.read()
            if not ok or (args.max_frames and k + 1 >= args.max_frames):
                break
            k += 1
            while idx + 1 < len(results) and results[idx + 1][0] <= k:
                idx += 1
            fk, dets, cyc, _ = results[idx]
            last.update(dets=dets if fk <= k else [], cycles=cyc)
            if not emit(frame, fps_lines(cyc, thr_all, lat_all, hm.size, transport.name)):
                break
            if shown_ok:
                time.sleep(max(0.0, 1.0 / vfps - 0.001))
        cap.release()
    if writer is not None:
        writer.release()
    if shown_ok:
        cv2.destroyAllWindows()
    n = stats["frames_inferred"]
    L = getattr(transport, "L", None)
    stats.update(
        npu_cycles_mean=float(np.mean(cycles)) if cycles else None,
        npu_fps=(Y.F_CLK / float(np.mean(cycles))) if cycles else None,
        throughput_fps=(n / wall_infer) if n else None,
        latency_e2e_fps=(1.0 / float(np.mean(seg["latency"]))) if seg["latency"] else None,
        e2e_fps=(n / wall_infer) if n else None,
        timing={k: pct(v) for k, v in seg.items()},
        round_trips_per_frame={k: (float(np.mean(v)) if v else 0.0) for k, v in rts.items()},
        retries_total=retries, link_stats=dict(L.stats) if L else None,
        link_events=(L.events[:50] if L is not None and hasattr(L, "events") else None),
        wall_s=round(wall_infer, 2), video_frames=nframes, out=str(args.out) if args.out else None,
        note="NPU fps: RTL counter / configured 93.75 MHz. throughput_fps: frames / wall clock of the inference "
             "pass (= e2e_fps). latency_e2e_fps: 1 / mean per-frame latency (preprocess..draw).")
    return stats


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--video", required=True)
    ap.add_argument("--transport", choices=["serial", "udp", "udpraw", "pc"], default="serial")
    ap.add_argument("--port", help="COMx for serial")
    ap.add_argument("--baud", type=int, default=Y.DEFAULT_BAUD)
    ap.add_argument("--udp", default="192.168.1.11:5005", help="board IP:port for --transport udp (A-version bitstream)")
    ap.add_argument("--udp-local", type=int, default=5006, help="local UDP port (0 = random)")
    ap.add_argument("--window", type=int, default=1, help="UDP: WRITE/READ datagrams in flight (1..4)")
    ap.add_argument("--overlap", action="store_true", help="overlap PC preprocess / decode+draw with the link")
    ap.add_argument("--perf", action="store_true", help="also read the 139x8 per-layer perf counters every frame")
    ap.add_argument("--raw-dev", default=r"\Device\NPF_{F642E530-DD95-44EE-AC31-AF2B6E00B1EB}", help="Npcap device for --transport udpraw")
    ap.add_argument("--raw-src-mac", default="FC-5C-EE-DB-16-09"); ap.add_argument("--raw-src-ip", default="192.168.1.100")
    ap.add_argument("--raw-dst-mac", default="02-00-00-56-35-01")
    ap.add_argument("--pack", default=str(Y.DEFAULT_PACK))
    ap.add_argument("--netload", action="store_true", help="upload descriptors/params first (once per power-on)")
    ap.add_argument("--mode", choices=["live", "sampled"], default="live")
    ap.add_argument("--every", type=int, default=30, help="sampled mode: infer every N-th frame")
    ap.add_argument("--thr", type=float, default=0.3)
    ap.add_argument("--max-frames", type=int, default=0)
    ap.add_argument("--out", default=None, help="annotated MP4 to write")
    ap.add_argument("--no-show", action="store_true")
    ap.add_argument("--timeout", type=float, default=60)
    a = ap.parse_args(argv)
    HA = Y._host_api()
    pack, net = Y.load_net(argparse.Namespace(pack=a.pack))
    size = Y.pack_size(net)
    hm = HA.HostModel(size=size)
    if a.transport == "pc":
        tr = PcTransport(size)
    else:
        if a.transport == "serial":
            if not a.port:
                raise SystemExit("--port COMx required for --transport serial")
            L = Y.Link(a.port, a.baud)
        elif a.transport == "udpraw":
            # requests as complete Ethernet frames via Npcap, checksums computed here (NIC offload bypassed)
            L = Y.Link("udpraw:" + a.udp, a.baud, udp_local=a.udp_local, window=a.window,
                       raw=dict(dev=a.raw_dev, src_mac=a.raw_src_mac, dst_mac=a.raw_dst_mac, src_ip=a.raw_src_ip))
        else:
            L = Y.Link("udp:" + a.udp, a.baud, udp_local=a.udp_local, window=a.window)
        tr = BoardTransport(L, pack, net, hm.head_shapes(), a.timeout, perf=a.perf)
        tr.name = a.transport
        if a.netload:
            tr.netload()
    stats = run(a, tr, hm)
    print(json.dumps(stats, indent=1))
    out_dir = Path(Y.OUT); out_dir.mkdir(parents=True, exist_ok=True)
    (out_dir / (time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()) + "_video.json")).write_text(json.dumps(stats, indent=1), encoding="utf-8")
    return stats


if __name__ == "__main__":
    main()
