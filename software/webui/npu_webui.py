"""Browser UI on the PC for the Linux + NPU + Ethernet SoC (docs/soc/linux_npu_eth_webui.md).

    python npu_webui.py --pack-dir <board_pack_eth_v2_fast> --port udpraw:192.168.1.11:5005 --tty COM3
    then open http://127.0.0.1:8080

Panels: board status (PING, INTEG_ID, OWNER, model present), model upload (netload, DDRCRC checked), inference on a
demo photo or an uploaded image (boxes drawn in the browser, NPU cycles, check against the PC integer reference when
the pack has a golden for that input), and the Linux serial console in the browser.
It reuses the unchanged yolo_host.py / v5proto.py / sw/host_api.py of the board pack (same protocol, same
pre/post-processing as `yolo_host.py frame/demo`); it never programs the FPGA. Needs numpy; opencv-python for
uploaded images (demo photos also work without it, from the pack's input_q.bin); pyserial for --tty COMx.
Serves 127.0.0.1 only unless --host is given."""
import argparse
import atexit
import shutil
import subprocess
import base64
import json
import mimetypes
import re
import struct
import sys
import threading
import time
import traceback
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

HERE = Path(__file__).resolve().parent
F_CLK = 93.75e6
def _scale(frame):
    """Text/line scale factor: 1.0 up to 640 px, grows with the frame so labels stay readable after the browser shrinks it."""
    return max(1.0, max(frame.shape[:2]) / 640.0)


def draw_dets(frame, dets, thr=0.0):
    """Per-class colour (yolo_host._palette), filled label background, size scaled with the frame (video_host.draw style)."""
    import cv2
    import yolo_host
    out = frame.copy()
    k = _scale(out)
    fs, ft, lw = 0.7 * k, max(1, round(2 * k)), max(2, round(2 * k))
    for d in dets:
        if d["score"] < thr:
            continue
        x1, y1, x2, y2 = [int(round(v)) for v in d["clipped_xyxy"]]
        col = yolo_host._palette(d["class_index"])
        cv2.rectangle(out, (x1, y1), (x2, y2), col, lw)
        lab = f"{d['class_name']} {d['score']:.2f}"
        (tw, th), base = cv2.getTextSize(lab, cv2.FONT_HERSHEY_SIMPLEX, fs, ft)
        pad = max(2, int(4 * k))
        ty = max(th + 2 * pad, y1)
        cv2.rectangle(out, (x1, ty - th - 2 * pad), (x1 + tw + 2 * pad, ty + base // 2), col, -1)
        cv2.putText(out, lab, (x1 + pad, ty - pad), cv2.FONT_HERSHEY_SIMPLEX, fs, (0, 0, 0), ft, cv2.LINE_AA)
    return out


def draw_banner(frame, txt, color=(0, 0, 0), bottom=False):
    """Full-width text bar (top or bottom), scaled with the frame."""
    import cv2
    k = _scale(frame)
    fs, ft = 0.6 * k, max(1, round(2 * k))
    (tw, th), base = cv2.getTextSize(txt, cv2.FONT_HERSHEY_SIMPLEX, fs, ft)
    h, w = frame.shape[:2]
    bh = th + base + int(14 * k)
    y0 = h - bh if bottom else 0
    cv2.rectangle(frame, (0, y0), (w, y0 + bh), color, -1)
    cv2.putText(frame, txt, (int(8 * k), y0 + int(7 * k) + th), cv2.FONT_HERSHEY_SIMPLEX, fs, (255, 255, 255), ft, cv2.LINE_AA)
INTEG_LNE1 = 0x4C4E4531
R_OWNER, R_INTEG = 0x1C0, 0x1C4


# ---------------------------------------------------------------- serial console
class Console:
    """Linux console bytes buffered for the browser. Backend: pyserial (COMx) or tcp:HOST:PORT (a TCP serial bridge)."""

    def __init__(self, spec, baud):
        self.spec, self.buf, self.base, self.lock, self.cv = spec, bytearray(), 0, threading.Lock(), threading.Condition()
        self.err = None
        if spec.startswith("tcp:"):
            import socket
            _, host, port = spec.split(":")
            self.sock = socket.create_connection((host, int(port)))
            self._rd, self._wr = (lambda: self.sock.recv(4096)), self.sock.sendall
        else:
            try:
                import serial
            except ImportError:
                raise SystemExit("--tty COMx needs pyserial (pip install pyserial)")
            self.ser = serial.Serial(spec, baud, timeout=0.05)
            def rd():                                    # return as soon as one byte is there (read(4096) waits
                b = self.ser.read(1)                     # the whole 50 ms timeout: 1 KiB rvmon blocks crawled)
                return b + self.ser.read(self.ser.in_waiting) if b and self.ser.in_waiting else b
            self._rd, self._wr = rd, self.ser.write
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self):
        while True:
            try:
                d = self._rd()
            except Exception as e:                       # port closed / unplugged: report, stop reading
                self.err = f"{type(e).__name__}: {e}"
                with self.cv:
                    self.cv.notify_all()
                return
            if not d:
                if self.spec.startswith("tcp:"):
                    self.err = "TCP bridge closed"; return
                continue
            with self.cv:
                self.buf += d
                if len(self.buf) > 1 << 20:              # keep the last 1 MiB
                    cut = len(self.buf) - (1 << 19)
                    del self.buf[:cut]; self.base += cut
                self.cv.notify_all()

    def read_since(self, pos, wait):
        with self.cv:
            end = self.base + len(self.buf)
            if pos >= end and wait > 0 and not self.err:
                self.cv.wait(wait)
                end = self.base + len(self.buf)
            pos = max(pos, self.base)
            return end, bytes(self.buf[pos - self.base:])

    def write(self, data):
        with self.lock:
            self._wr(data)

    def set_baud(self, baud):
        """True when the host port now runs at `baud` (a TCP bridge has no baud rate: always True)."""
        if not hasattr(self, "ser"):
            return True
        try:
            self.ser.baudrate = baud
            return self.ser.baudrate == baud
        except Exception:
            self.ser.baudrate = 115200
            return False

    def pos(self):
        with self.cv:
            return self.base + len(self.buf)

    def mode(self):
        """rvmon / Linux / unknown from the last prompt in the console stream (no bytes are sent)."""
        with self.cv:
            tail = bytes(self.buf[-4096:])
        m, s = tail.rfind(b"MON>"), max(tail.rfind(b"# "), tail.rfind(b"login:"))
        if m < 0 and s < 0:
            return "unknown"
        return "rvmon" if m > s else "linux"

    def read_line(self, pos, timeout):
        """Next complete console line at or after `pos`: (text without CR/LF, position after it); (None, pos) on
        timeout. Lines are what the board prints, so the caller's state only moves on real board output."""
        t_end = time.time() + timeout
        while True:
            end, d = self.read_since(pos, 0)
            i = d.find(b"\n")
            if i >= 0:
                return d[:i].decode("utf-8", "replace").rstrip("\r"), max(pos, self.base) + i + 1
            rem = t_end - time.time()
            if rem <= 0 or self.err:
                return None, pos
            self.read_since(end, min(0.2, rem))          # block until bytes arrive after `end`


    def wait_text(self, start, text, timeout):
        """Console output since position `start` once it contains `text` (None on timeout)."""
        t_end = time.time() + timeout
        while time.time() < t_end:
            _, d = self.read_since(start, 0.2)
            s = d.decode("utf-8", "replace")
            if text in s:
                return s
        return None

    def run(self, cmd, marker, timeout):
        """Type one shell line (shown in the browser terminal like any command); output up to `marker`.
        The marker is printed by `echo A''B` so the echoed command line itself does not match."""
        a, b = marker[:len(marker) // 2], marker[len(marker) // 2:]
        p = self.pos()
        self.write(f"{cmd}; echo {a}''{b}\r".encode())
        out = self.wait_text(p, marker + "\r\n", timeout) or self.wait_text(p, marker + "\n", 0.1)
        if out is None:
            raise RuntimeError(f"Linux 终端 {timeout} s 内没有回应（是否停在 Shell 提示符？可按终端里的 Ctrl+C）")
        return out[:out.rindex(marker)]

    def put_file(self, data, dest):
        """Send a file to the Linux shell (same protocol as scripts/linux/serial_put.ps1): gzip + base64 lines,
        received with echo off by `head -c`, decoded with busybox, md5 checked. 64 B every 10 ms (6.4 KB/s)."""
        import gzip
        import hashlib
        b64 = base64.b64encode(gzip.compress(data, 9)).decode()
        payload = "".join(b64[i:i + 76] + "\n" for i in range(0, len(b64), 76)).encode()
        p = self.pos()
        self.write(f"stty -echo; head -c {len(payload)} > {dest}.b64; stty echo; echo RX_''DONE\r".encode())
        time.sleep(0.8)
        t0 = time.time()
        for i in range(0, len(payload), 64):
            self.write(payload[i:i + 64])
            time.sleep(max(0.0, t0 + (i // 64 + 1) * 0.010 - time.time()))
        if self.wait_text(p, "RX_DONE\r", 30) is None:
            raise RuntimeError("Linux 没有收完文件（串口丢字节？）；在终端按 Ctrl+C 后重试")
        out = self.run(f"base64 -d {dest}.b64 | gunzip > {dest} && rm {dest}.b64 && chmod +x {dest}; md5sum {dest}",
                       "PUT_END", 60)
        md5 = hashlib.md5(data).hexdigest()
        if f"{md5}  {dest}" not in out:
            raise RuntimeError(f"{dest} md5 不一致（板上输出：{out.strip()[-200:]}）")
        return md5

class LocalConsole(Console):
    """Lazy PC PowerShell session, independent of the board UART."""
    def __init__(self, args):
        self.a, self.buf, self.base = args, bytearray(), 0
        self.lock = threading.RLock()
        self.cv = threading.Condition(self.lock)
        self.err, self.proc = None, None
        self.columns, self.rows = 100, 28

    def _append(self, data):
        with self.cv:
            self.buf += data
            if len(self.buf) > 1 << 20:
                cut = len(self.buf) - (1 << 19)
                del self.buf[:cut]; self.base += cut
            self.cv.notify_all()

    def info(self):
        pack = self.a.pack
        return {"ok": True, "cwd": str(self.a.pack_dir), "commands": [
            ["Get-Location", "查看 PC 当前目录"],
            ["yolo info", "读取板卡状态，无需板上 Linux"],
            [f"yolo netload --pack {pack}", "从 PC 上传模型"],
            ["Get-ChildItem demo*", "查看本地图像和视频"],
            ["yolo frame --help", "查看 PC 预处理和解码的图片推理命令"],
            ["python --version", "使用网页服务相同的 Python 环境"]]}

    def start(self):
        from local_pty import ConPtyProcess
        with self.lock:
            if self.proc is not None and self.proc.poll() is None:
                return self.info()
            previous, self.proc = self.proc, None
            if previous is not None:
                threading.Thread(target=previous.close, daemon=True).start()
            exe = shutil.which("pwsh") or shutil.which("powershell")
            if exe is None:
                raise RuntimeError("PC 上找不到本地终端程序")
            quote = lambda v: "'" + str(v).replace("'", "''") + "'"
            params = ["--port", self.a.port, "--udp-local", str(self.a.udp_local + 1),
                      "--raw-dev", self.a.raw_dev, "--raw-src-mac", self.a.raw_src_mac,
                      "--raw-src-ip", self.a.raw_src_ip, "--raw-dst-mac", self.a.raw_dst_mac]
            helper = " ".join(quote(v) for v in [sys.executable, self.a.pack_dir / "yolo_host.py", *params])
            init = "[Console]::InputEncoding=[System.Text.UTF8Encoding]::new($false); [Console]::OutputEncoding=[System.Text.UTF8Encoding]::new($false); $OutputEncoding=[Console]::OutputEncoding; "
            init += "function python { & " + quote(sys.executable) + " @args }; "
            init += "function yolo { & " + helper + " @args }"
            encoded = base64.b64encode(init.encode("utf-16le")).decode("ascii")
            self.err = None
            self.proc = ConPtyProcess([exe, "-NoLogo", "-NoProfile", "-NoExit", "-EncodedCommand", encoded],
                                     self.a.pack_dir, self.columns, self.rows)
            threading.Thread(target=self._read_process, args=(self.proc,), daemon=True).start()
            return self.info()

    def _read_process(self, p):
        try:
            while True:
                data = p.read()
                if not data:
                    break
                if self.proc is p:
                    self._append(data)
        finally:
            if self.proc is p:
                self.err = "本地终端已退出，点击重启可重新打开"
                with self.cv:
                    self.cv.notify_all()

    def write(self, data):
        self.start()
        self.proc.write(data)

    def resize(self, columns, rows):
        self.columns, self.rows = max(20, min(400, columns)), max(5, min(200, rows))
        p = self.proc
        if p is not None and p.poll() is None:
            p.resize(self.columns, self.rows)
        return {"ok": True}

    def close(self):
        with self.lock:
            p, self.proc = self.proc, None
        if p is not None:
            p.close()

# ---------------------------------------------------------------- rvmon loader + bare-metal CoreMark (cmrun)
class CmRun:
    """Drives rvmon (firmware/linux/rvmon.c) on the console: 'L' block loads with per-block K/N acks and the final
    DONE crc, 'B' boot, then follows the cmrun blob (docs/soc/cmrun.md) through CoreMark, the local RAM restore and
    rvmon's restart. Every state change is driven by a board line; each wait has its own timeout."""
    BLOB_ADDR, DTB_ADDR = 0xC0000000, 0xC8000000

    def __init__(self, console, blob, dtb, logdir):
        self.c, self.blob, self.dtb, self.logdir = console, blob, dtb, logdir
        self.st = {"state": "idle", "running": False, "progress": 0.0, "message": "", "log": "", "ok": None, "run": 0}
        self.history = []  # Current server session only; saved logs are not reloaded.

    def _set(self, **kw):
        self.st.update(kw)

    def _line(self, timeout, what):
        ln, self.p = self.c.read_line(self.p, timeout)
        if ln is None:
            raise RuntimeError(f"等待{what}超时（{timeout} s）")
        return ln

    def _expect(self, prefixes, timeout, what):
        """Skip lines until one starts with a prefix; a line starting with ERR fails at once."""
        t_end = time.time() + timeout
        while True:
            ln = self._line(max(0.1, t_end - time.time()), what)
            if ln.startswith("ERR"):
                raise RuntimeError(f"rvmon 拒绝：{ln}")
            for p in prefixes:
                if ln.startswith(p):
                    return ln

    def probe(self):
        """rvmon answers a stray LF with its help and MON>; the Linux shell answers with a new "# " prompt."""
        p0 = self.p = self.c.pos()
        self.c.write(b"\n")
        t_end = time.time() + 2.0
        while True:
            ln, self.p = self.c.read_line(self.p, max(0.0, t_end - time.time()))
            if ln is None:
                break
            if ln.startswith("MON>"):
                return "rvmon"
            if "login:" in ln:
                return "linux"
        tail = self.c.read_since(p0, 0)[1]
        return "linux" if tail.rstrip().endswith(b"#") else "unknown"

    def _load(self, addr, data, name, p0, p1):
        crc = zlib.crc32(data) & 0xFFFFFFFF
        self._set(state=f"load_{name}", message=f"加载 {name}（{len(data)} B）到 {addr:#010x}")
        self.p = self.c.pos()
        self.c.write(b"L" + struct.pack("<3I", addr, len(data), crc))
        self._expect(["OK"], 3, f"{name} 加载应答")
        off, naks = 0, 0
        while off < len(data):
            blk = data[off:off + 1024]
            self.c.write(blk + struct.pack("<I", zlib.crc32(blk) & 0xFFFFFFFF))
            ln = self._expect(["K", "N"], 3, f"{name} 第 {off // 1024} 块确认")
            if ln.startswith("N"):
                naks += 1
                if naks > 8:
                    raise RuntimeError(f"{name} 第 {off // 1024} 块重发 8 次仍失败")
                continue
            naks, off = 0, off + len(blk)
            self._set(progress=p0 + (p1 - p0) * off / len(data))
        ln = self._expect(["DONE"], 10, f"{name} 整体校验")
        if ln.split()[1] != f"{crc:08x}":
            raise RuntimeError(f"{name} 整体 CRC 不符：板上 {ln.split()[1]}，PC {crc:08x}")
        self._expect(["MON>"], 3, "MON>")

    def start(self):
        if self.st["running"]:
            raise RuntimeError("跑分正在进行")
        if not self.blob.is_file() or not self.dtb.is_file():
            raise RuntimeError(f"缺少跑分包 {self.blob.name} 或 {self.dtb.name}")
        self.st = {"state": "probe", "running": True, "progress": 0.0, "message": "确认板上停在 rvmon", "log": "",
                   "ok": None, "run": self.st["run"] + 1}
        threading.Thread(target=self._run, daemon=True).start()

    def _run(self):
        log_start = None
        try:
            mode = self.probe()
            if mode != "rvmon":
                raise RuntimeError("板上不在 rvmon（Linux 正在运行？）。按 KEY0 复位 CPU 后重试" if mode == "linux"
                                   else "板上没有回应 MON>：确认串口和位流，必要时按 KEY0")
            blob, dtb = self.blob.read_bytes(), self.dtb.read_bytes()
            self._load(self.BLOB_ADDR, blob, "cmrun.bin", 0.0, 0.85)
            self._load(self.DTB_ADDR, dtb, "dtb", 0.85, 0.9)
            self._set(state="boot", message="启动跑分包")
            log_start = self.c.pos()
            self.p = log_start
            self.c.write(b"B" + struct.pack("<2I", self.BLOB_ADDR, self.DTB_ADDR))
            self._expect(["BOOT entry=c0000000"], 3, "BOOT 应答")
            ln = self._expect(["CMRUN COPY OK", "CMRUN ERR", "CMRUN TRAP"], 5, "CoreMark 搬入片上 RAM")
            if not ln.startswith("CMRUN COPY OK"):
                raise RuntimeError(ln)
            self._set(state="running", progress=0.9, message="CoreMark 运行中（6000 次迭代，约 16 s）")
            t0, trap, t_boot, run_s = time.time(), None, None, None
            while True:
                ln = self._line(90, "CoreMark 结果")
                if ln.startswith("V2_BOOT"):
                    t_boot = time.perf_counter()
                elif ln.startswith("2K performance") and t_boot is not None:
                    run_s = time.perf_counter() - t_boot
                self.st["log"] = self.c.read_since(log_start, 0)[1].decode("utf-8", "replace")
                if ln.startswith("CMRUN TRAP") or ln.startswith("CMRUN ERR"):
                    trap = ln
                if ln.startswith("CMRUN RESUME") or trap:
                    break
                if ln.startswith("T068_END"):
                    self._set(progress=0.95, message=f"CoreMark 完成（{time.time() - t0:.1f} s），恢复 rvmon")
            self._set(state="restore", message="把 rvmon 写回片上 RAM")
            ln = self._expect(["CMRUN RESTORE OK", "CMRUN ERR"], 10, "片上 RAM 恢复")
            if ln.startswith("CMRUN ERR"):
                raise RuntimeError(ln)
            self._expect(["RVMON 1"], 5, "rvmon 重新启动")
            ln = self._expect(["D2 PASS", "D2 FAIL"], 60, "rvmon 自检")
            self._expect(["MON>"], 5, "MON>")
            log = self.c.read_since(log_start, 0)[1].decode("utf-8", "replace")
            self.st["log"] = log
            if trap:
                raise RuntimeError(f"跑分过程中发生异常，已恢复到 rvmon：{trap}")
            if ln.startswith("D2 FAIL"):
                raise RuntimeError(f"恢复后 rvmon 自检失败：{ln}")
            stamp = time.strftime("%Y%m%d_%H%M%S")
            if self.logdir:
                (self.logdir / f"cmrun_{stamp}.log").write_text(log, encoding="utf-8")
            self.history.append({"time": stamp, "log": log, "run_s": run_s})
            self._set(state="ready", running=False, ok=True, progress=1.0, message="完成，rvmon 已恢复（MON>）")
        except Exception as e:
            if log_start is not None:
                self.st["log"] = self.c.read_since(log_start, 0)[1].decode("utf-8", "replace")
            self._set(state="error", running=False, ok=False, message=str(e))

class LinuxBoot(CmRun):
    """rvload.ps1 -Mode boot in the UI: from rvmon, 'S' to 1.5625 Mbaud (rvmon reverts by itself when the host never
    confirms with 'Y'), 'L' OpenSBI / kernel / DTB with per-block acks and DONE crc, 'B' 0xCFC0_0000; back at 115200,
    wait for the login prompt, log in as root, wait for "# ", then copy npuctl + the head layout (Board.linux_deploy)."""
    SBI_ADDR, KERNEL_ADDR, DTB_ADDR = 0xCFC00000, 0xC0000000, 0xC8000000

    def __init__(self, console, linux_dir, board):
        super().__init__(console, None, None, None)
        self.dir, self.board = linux_dir, board
        self.files = {"sbi": linux_dir / "fw_jump.bin", "kernel": linux_dir / "Image-hz100",
                      "dtb": linux_dir / "riscvcpu-mmu-256m-npu-fifo128.dtb"}

    def start(self, deploy=True):
        if self.st["running"]:
            raise RuntimeError("Linux 启动正在进行")
        missing = [f.name for f in self.files.values() if not f.is_file()]
        if missing:
            raise RuntimeError(f"缺少文件：{', '.join(missing)}（--linux-dir {self.dir}）")
        self.st = {"state": "probe", "running": True, "progress": 0.0, "message": "确认板上停在 rvmon", "log": "",
                   "ok": None, "run": self.st["run"] + 1, "baud": 115200}
        threading.Thread(target=self._run, args=(deploy,), daemon=True).start()

    def _speed(self):
        self.p = self.c.pos()
        self.c.write(b"S" + struct.pack("<I", 4))                 # 6.25 MHz / 4 = 1.5625 Mbaud (rvload's working rate)
        self._expect(["OK"], 3, "提速应答")
        time.sleep(0.03)
        if not self.c.set_baud(1562500):
            self._expect(["S REVERT"], 4, "rvmon 回退 115200")
            self._expect(["MON>"], 3, "MON>")
            return 115200
        self.p = self.c.pos()
        self.c.write(b"Y")
        try:
            self._expect(["S OK"], 1.5, "提速确认")
            self._expect(["MON>"], 3, "MON>")
            return 1562500
        except RuntimeError:
            self.c.set_baud(115200)
            self.p = self.c.pos()
            self._expect(["S REVERT"], 4, "rvmon 回退 115200")
            self._expect(["MON>"], 3, "MON>")
            return 115200

    def _run(self, deploy):
        t0 = time.time()
        try:
            mode = self.probe()
            if mode != "rvmon":
                raise RuntimeError("Linux 已经在运行（按 KEY0 可回到 rvmon 重新启动）" if mode == "linux"
                                   else "板上没有回应 MON>：确认串口和位流，必要时按 KEY0")
            self._set(state="speed", message="串口提速")
            baud = self._speed()
            self._set(baud=baud, message=f"加载速率 {baud} baud")
            imgs = [(self.SBI_ADDR, self.files["sbi"].read_bytes(), "OpenSBI"),
                    (self.KERNEL_ADDR, self.files["kernel"].read_bytes(), "内核 Image"),
                    (self.DTB_ADDR, self.files["dtb"].read_bytes(), "DTB")]
            total, done = sum(len(d) for _, d, _ in imgs), 0
            for addr, data, name in imgs:
                p0 = 0.85 * done / total
                done += len(data)
                self._load(addr, data, name, p0, 0.85 * done / total)
            self._set(state="boot", progress=0.86, message="启动 OpenSBI → Linux")
            self.p = self.c.pos()
            self.c.write(b"B" + struct.pack("<2I", self.SBI_ADDR, self.DTB_ADDR))
            self._expect(["BOOT entry=cfc00000"], 5, "BOOT 应答")
            time.sleep(0.02)
            self.c.set_baud(115200)                               # rvmon returns to the default rate before jumping
            log_start = self.p
            if self.c.wait_text(log_start, "Linux version", 30) is None:
                raise RuntimeError("30 s 内没有看到内核启动信息")
            self._set(progress=0.9, message="内核启动中")
            if self.c.wait_text(log_start, "login:", 120) is None:
                raise RuntimeError("120 s 内没有出现登录提示")
            p = self.c.pos()
            self.c.write(b"root\r")
            if self.c.wait_text(p, "# ", 30) is None:
                raise RuntimeError("登录后没有出现 Shell 提示符")
            boot_s = time.time() - t0
            self._set(state="shell", progress=0.95, message=f"已进入 Shell（{boot_s:.0f} s）")
            if deploy and self.board.a.npuctl is not None and self.board.a.npuctl.is_file():
                self._set(state="deploy", message="部署 npuctl 到 /tmp/n")
                self.board.linux_deploy(self.c)
            self._set(state="ready", running=False, ok=True, progress=1.0,
                      message=f"Linux 已就绪（{time.time() - t0:.0f} s，加载 {baud} baud）" +
                              ("，npuctl 已部署" if deploy and self.board.a.npuctl else ""))
        except Exception as e:
            self.c.set_baud(115200)
            self._set(state="error", running=False, ok=False, message=str(e))




# ---------------------------------------------------------------- board side
def make_meta(net, hm):
    """/tmp/n.meta for `npuctl detect`: input size, stop layer, and the 9 head views (base, H, W, C, pixel stride,
    INT8 scale) in host_api HEAD_ORDER (reg/obj/cls x level 0..2)."""
    lines = [f"size {hm.size}", f"last {net['last_layer']}"]
    for n in sorted(net["heads"], key=lambda n: (int(n[-1]), ("reg_preds", "obj_preds", "cls_preds").index(n.split(".")[1]))):
        v = net["views"][n]
        lines.append(f"head {n} {v['base']:#x} {v['H']} {v['W']} {v['C']} {v['stride']} {hm.head_scale[n]!r}")
    return "\n".join(lines) + "\n"


BENCH_TYPES = {"standard": 1, "pointwise": 2, "depthwise": 3}


def bench_pack(pack_dir, pack, net, layer):
    """Layer file for `npuctl bench` (linux/npu/npuctl.c): 32-word header (geometry, input/output views of net.json,
    whole-network MACs), name, weights [cout][ky][kx][cin/groups], bias, mult, shift, LUT. The integer parameters come
    from the pack's exported reference (sw/int_ref.build_model, evidence/vectors[_320]), i.e. the same numbers the PC
    integer golden uses."""
    import numpy as np
    import int_ref
    size = 2 * net["views"][net["input"]]["H"]
    model = int_ref.build_model(pack_dir / "evidence" / ("vectors" if size == 416 else f"vectors_{size}"))
    q = model["layers"][layer]
    if q["type"] not in BENCH_TYPES or q["name"] != net["layers"][layer]["name"]:
        raise ValueError(f"layer {layer} ({q['type']}) cannot be benchmarked")
    vi, vo = net["views"][q["inputs"][0]], net["views"][q["output"]]
    w = q["weight"]                                        # (cout, cin/groups, k, k)
    cout, cg, k = w.shape[0], w.shape[1], w.shape[2]
    macs_total = 0
    for r in model["layers"]:
        if r["type"] in ("standard", "pointwise", "depthwise", "pred"):
            v = net["views"][r["output"]]
            macs_total += v["H"] * v["W"] * r["weight"].shape[0] * r["weight"].shape[1] * r["weight"].shape[2] ** 2
    lut = q.get("lut")
    lutn = 0 if lut is None else (lut.shape[0] if lut.ndim == 2 else 1)
    hdr = [0x48434E42, layer, BENCH_TYPES[q["type"]], cg * q["groups"], cout, k, q["stride"], q["pad"],
           q["pad_value"] & 0xFFFFFFFF, q["groups"], int(q["act"] == "silu"), lutn,
           vi["base"], vi["H"], vi["W"], vi["C"], vi["stride"], vo["base"], vo["H"], vo["W"], vo["C"], vo["stride"],
           macs_total, net["last_layer"]] + [0] * 8
    out = bytearray(struct.pack("<32I", *hdr)) + q["name"].encode()[:64].ljust(64, b"\0")
    wb = w.transpose(0, 2, 3, 1).astype(np.int8).tobytes()
    out += wb + bytes(-len(wb) % 4)
    out += q["bias"].astype("<i4").tobytes() + q["mult"].astype("<i4").tobytes()
    sb = q["shift"].astype(np.uint8).tobytes()
    out += sb + bytes(-len(sb) % 4)
    if lut is not None:
        out += lut.astype(np.int8).tobytes()
    return bytes(out), {"layer": layer, "name": q["name"], "type": q["type"], "macs_layer": vo["H"] * vo["W"] * cout * cg * k * k,
                        "macs_net": macs_total, "in": [vi["H"], vi["W"], vi["C"]], "out": [vo["H"], vo["W"], vo["C"]], "k": k,
                        "stride": q["stride"]}


def jpeg_size(path):
    """(h, w) from a baseline/progressive JPEG SOF marker (used only when opencv is missing)."""
    b = Path(path).read_bytes()
    i = 2
    while i + 9 < len(b):
        if b[i] != 0xFF:
            i += 1; continue
        m = b[i + 1]
        if m in (0xC0, 0xC1, 0xC2):
            h, w = struct.unpack(">HH", b[i + 5:i + 9])
            return h, w
        i += 2 + struct.unpack(">H", b[i + 2:i + 4])[0]
    raise ValueError("no JPEG SOF marker")


class Board:
    def __init__(self, a):
        sys.path.insert(0, str(a.pack_dir)); sys.path.insert(0, str(a.pack_dir / "sw"))
        import numpy as np
        import v5proto as P
        import yolo_host as Y
        self.np, self.P, self.Y = np, P, Y
        try:
            import cv2  # noqa: F401
            self.cv2 = True
        except ImportError:
            self.cv2 = False
            import types                     # host_api imports cv2 at module level; the demo-photo path never calls it
            sys.modules["cv2"] = types.ModuleType("cv2")
        self.a, self.lock, self.link = a, threading.Lock(), None
        self.packs = {p.name: p for p in (a.pack_dir / "net_pack", a.pack_dir / "net_pack_320") if (p / "net.json").is_file()}
        self.pack = a.pack if a.pack in self.packs else next(iter(self.packs), None)
        self.job = {"name": None, "running": False, "progress": 0.0, "message": "", "ok": None}
        self.hm = {}
        self.live = {"running": False, "stop": False, "frame": None, "seq": 0, "stats": {}, "error": None}

    def L(self):
        if self.link is None:
            a = self.a
            self.link = self.Y.Link(a.port, self.Y.DEFAULT_BAUD, timeout=a.timeout, udp_local=a.udp_local, window=1,
                                    raw=dict(dev=a.raw_dev, src_mac=a.raw_src_mac, dst_mac=a.raw_dst_mac, src_ip=a.raw_src_ip))
        return self.link

    def net(self, name=None):
        pack = self.packs[name or self.pack]
        return pack, json.loads((pack / "net.json").read_text(encoding="utf-8"))

    def model(self, size):
        if size not in self.hm:
            import host_api                          # reads <pack>/evidence/vectors[_<size>] as yolo_host demo does
            self.hm[size] = host_api.HostModel(size=size)
        return self.hm[size]

    def status(self, model=False):
        """Ethernet (NPU) side. A failed request drops the link object, so the next call reopens Npcap / the socket
        (the adapter may have come up after the UI started). model=True also runs the 331-upload DDRCRC check."""
        res = {"packs": list(self.packs), "pack": self.pack, "cv2": self.cv2, "eth_ok": False}
        with self.lock:
            try:
                L = self.L()
                t0 = time.time()
                ident = L.xfer(self.P.PING).value
                rtt = (time.time() - t0) * 1e3
                integ, owner = L.reg_rd(R_INTEG), L.reg_rd(R_OWNER)
            except Exception as e:
                self.link = None
                msg = str(e)
                res["eth_error"] = ("电脑有线网卡未连接（网线、板卡上电/位流、网口灯）" if "pcap_sendpacket" in msg or "pcap" in msg.lower()
                                    else f"板卡无应答（检查板卡上电、位流和网线；先降温；full4 位流可长按 KEY1 约 2 s 复位以太网）：{msg[:80]}")
                return res
            res.update({"eth_ok": True, "id": f"{ident:#010x}", "integ": f"{integ:#010x}", "integ_ok": integ == INTEG_LNE1,
                        "owner": "CPU (Linux)" if owner & 1 else "HOST (PC)", "owner_raw": owner, "rtt_ms": round(rtt, 2)})
            if model and self.pack and not owner & 1 and not self.live["running"]:
                res["model_bad"] = self._model_bad(L)
                res["model_loaded"] = res["model_bad"] == 0
            return res

    def _model_bad(self, L):
        """Number of the pack's uploads that are not in DDR byte for byte (DDRCRC of every upload, whole 32-byte
        lines). All of them, not only the first: a CPU reset (KEY0) reruns the rvmon self-test, whose sparse writes
        hit a few words inside the parameters."""
        pack, net = self.net()
        bad = 0
        for u in net["uploads"]:
            b = (pack / u["file"]).read_bytes()
            n = len(b) // 32 * 32
            if n and L.ddr_crc(u["addr"], n) != (zlib.crc32(b[:n]) & 0xFFFFFFFF):
                bad += 1
        return bad

    def netload(self, name):
        if self.job["running"]:
            raise RuntimeError(f"{self.job['name']} 正在进行")
        self.pack = name
        self.job = {"name": f"netload {name}", "running": True, "progress": 0.0, "message": "", "ok": None}
        threading.Thread(target=self._netload, args=(name,), daemon=True).start()

    def _netload(self, name):
        try:
            pack, net = self.net(name)
            ups = net["uploads"]
            total = sum((pack / u["file"]).stat().st_size for u in ups)
            done, t0 = 0, time.time()
            with self.lock:
                L = self.L()
                for u in ups:
                    b = (pack / u["file"]).read_bytes()
                    b = b if len(b) % 32 == 0 else b + bytes(32 - len(b) % 32)
                    L.write(u["addr"], b)
                    if L.ddr_crc(u["addr"], len(b)) != (zlib.crc32(b) & 0xFFFFFFFF):
                        raise RuntimeError(f"DDRCRC mismatch after {u['file']} @ {u['addr']:#x}")
                    done += len(b)
                    self.job.update(progress=done / total, message=f"{done} / {total} B, {time.time() - t0:.1f} s")
            self.job.update(running=False, ok=True, message=f"{done} B in {time.time() - t0:.1f} s, DDRCRC verified")
        except Exception as e:
            self.job.update(running=False, ok=False, message=f"{type(e).__name__}: {e}")

    def photos(self):
        size = 2 * self.net()[1]["views"][self.net()[1]["input"]]["H"]
        d = self.a.pack_dir / ("demo" if size == 416 else f"demo_{size}")
        return d, sorted(p.name for p in d.glob("*.jpg")) if d.is_dir() else []

    def _prep(self, img_path):
        """Board input for one photo: (q int8 HWC, meta, h, w, HostModel, golden dir, net, preprocess ms)."""
        np = self.np
        pack, net = self.net()
        size = 2 * net["views"][net["input"]]["H"]
        gd = pack / "vectors" / Path(img_path).stem
        t = time.time()
        if self.cv2:
            import host_api
            img = host_api.read_image(img_path)
            hm = self.model(size)
            pre = hm.preprocess(img)
            q, meta, h, w = pre.q, pre.meta, img.shape[0], img.shape[1]
        elif (gd / "input_q.bin").is_file():          # demo photo without opencv: the pack's quantized input
            hm = self.model(size)
            h, w = jpeg_size(img_path)
            q = np.fromfile(gd / "input_q.bin", np.int8)
            meta = {"ratio": min(size / h, size / w), "orig_hw": (h, w), "size": size}
        else:
            raise RuntimeError("上传自己的图片需要 PC 上安装 opencv-python（pip install opencv-python）；示例图片不需要")
        return q, meta, h, w, hm, gd, net, (time.time() - t) * 1e3

    def infer(self, img_path, thr, verify):
        np, Y = self.np, self.Y
        q, meta, h, w, hm, gd, net, pre_ms = self._prep(img_path)
        size = meta["size"]
        timing = {"preprocess_ms": pre_ms}
        with self.lock:
            L = self.L()
            if L.reg_rd(R_OWNER) & 1:
                raise RuntimeError("Linux 正在占用 NPU（OWNER = CPU），请先在终端执行 npuctl release（板上为 /tmp/n release）")
            t = time.time(); L.write(net["views"][net["input"]]["base"], q.tobytes()); timing["upload_ms"] = (time.time() - t) * 1e3
            t = time.time(); err, cyc, _ = Y.npu_run(L, 0, net["last_layer"], timeout=60, perf=False)
            timing["run_wall_ms"] = (time.time() - t) * 1e3
            t = time.time()
            heads = {k: Y.read_view(L, net["views"][k]).reshape(hm.head_shapes()[k]) for k in net["heads"]}
            timing["readback_ms"] = (time.time() - t) * 1e3
        t = time.time()
        dets = [d for d in hm.postprocess(heads, meta) if d["score"] >= thr]
        timing["postprocess_ms"] = (time.time() - t) * 1e3
        res = {"image": Path(img_path).name, "size": size, "hw": [h, w], "err": err, "cycles": cyc,
               "npu_ms": round(cyc / F_CLK * 1e3, 2) if cyc else None, "detections": dets,
               "timing_ms": {k: round(v, 1) for k, v in timing.items()}, "check": None}
        if verify and (gd / "out.cls_preds.0.bin").is_file() and (gd / "input_q.bin").is_file() and \
                np.array_equal(np.fromfile(gd / "input_q.bin", np.int8), q.reshape(-1)):
            diff = sum(int((heads[k] != Y.golden(gd / f"{k}.bin", net["views"][k]).reshape(hm.head_shapes()[k])).sum())
                       for k in net["heads"])
            res["check"] = {"source": "pack golden (PC integer reference)", "head_bytes_differ": diff, "ok": diff == 0 and err == 0}
        return res

    # ------------------------------------------------------------ Linux side (through the serial console)
    def linux_deploy(self, console):
        """Copy npuctl (with watch/detect) to /tmp/n and the head layout of the current pack to /tmp/n.meta."""
        if self.a.npuctl is None or not self.a.npuctl.is_file():
            raise RuntimeError("找不到 npuctl（--npuctl 指定 Linux 版 npuctl 路径）")
        pack, net = self.net()
        hm = self.model(2 * net["views"][net["input"]]["H"])
        t = time.time()
        md5 = console.put_file(self.a.npuctl.read_bytes(), "/tmp/n")
        console.put_file(make_meta(net, hm).encode(), "/tmp/n.meta")
        return {"ok": True, "md5": md5, "seconds": round(time.time() - t, 1)}

    def linux_infer(self, console, img_path, thr):
        """PC uploads the input; Linux claims the NPU, runs it, decodes + NMS on the RISC-V CPU (`npuctl detect`) and
        releases; then the PC reads the same heads back and runs its own postprocess for comparison."""
        np, Y = self.np, self.Y
        q, meta, h, w, hm, gd, net, _ = self._prep(img_path)
        with self.lock:
            L = self.L()
            if L.reg_rd(R_OWNER) & 1:
                raise RuntimeError("Linux 已经占用 NPU，请先在终端执行 /tmp/n release")
            L.write(net["views"][net["input"]]["base"], q.tobytes())
            t = time.time()
            out = console.run(f"/tmp/n claim >/dev/null && /tmp/n detect {thr:.2f} {meta['ratio']!r}; /tmp/n release >/dev/null",
                              "LX_END", 30)
            wall = (time.time() - t) * 1e3
            if "DETECT_END" not in out:
                raise RuntimeError("Linux 端 detect 失败：" + out.strip()[-300:] +
                                   ("（/tmp/n 或 /tmp/n.meta 不在板上：先点“部署 Linux 程序”）" if "not found" in out or "No such" in out else ""))
            heads = {k: Y.read_view(L, net["views"][k]).reshape(hm.head_shapes()[k]) for k in net["heads"]}
        dets, summary = [], ""
        for ln in out.splitlines():
            m = re.match(r"DET (.+?)\s+([0-9.]+)\s+box (\S+) (\S+) (\S+) (\S+)\s+c(\d+)", ln.strip())
            if m:
                box = [float(m.group(i)) for i in range(3, 7)]
                dets.append({"class_name": m.group(1), "score": float(m.group(2)), "class_index": int(m.group(7)),
                             "bbox_xyxy": box, "clipped_xyxy": [min(max(box[0], 0), w), min(max(box[1], 0), h),
                                                                 min(max(box[2], 0), w), min(max(box[3], 0), h)]})
            elif ln.startswith("DETECT n="):
                summary = ln.strip()
        pc = [d for d in hm.postprocess(heads, meta) if d["score"] >= thr]
        same = len(pc) == len(dets) and all(
            a["class_index"] == b["class_index"] and abs(a["score"] - b["score"]) < 2e-3 and
            max(abs(x - y) for x, y in zip(a["bbox_xyxy"], b["bbox_xyxy"])) < 0.5 for a, b in zip(dets, pc))
        m = re.search(r"npu ([0-9.]+) ms \((\d+) cyc\).*CPU ([0-9.]+) ms", summary)
        return {"image": Path(img_path).name, "detections": dets, "linux_summary": summary, "wall_ms": round(wall, 1),
                "npu_ms": float(m.group(1)) if m else None, "cycles": int(m.group(2)) if m else None,
                "cpu_decode_ms": float(m.group(3)) if m else None, "pc_count": len(pc), "same_as_pc": same}

    # ------------------------------------------------------------ live video / camera
    def live_sources(self):
        d = self.a.pack_dir
        return [p.name for p in sorted(d.glob("demo*/*.mp4"))] + ["camera"]

    def live_start(self, src, thr, mode="pc"):
        if not self.cv2:
            raise RuntimeError("实时推理需要 PC 上安装 opencv-python")
        if self.live["running"]:
            self.live["thr"] = thr
            return {"ok": True}
        path = next((p for p in self.a.pack_dir.glob("demo*/*.mp4") if p.name == src), None)
        if src != "camera" and path is None:
            raise RuntimeError(f"没有视频 {src}")
        if mode == "edge" and getattr(self, "console", None) is None:
            raise RuntimeError("Linux 边缘模式需要串口（--tty）")
        self.live.update(running=True, stop=False, error=None, thr=thr, src=src, stats={}, mode=mode)
        threading.Thread(target=self._live, args=(path,), daemon=True).start()
        return {"ok": True}

    def _live(self, path):
        import cv2
        Y, lv = self.Y, self.live
        try:
            cap = cv2.VideoCapture(0, cv2.CAP_DSHOW) if path is None else cv2.VideoCapture(str(path))
            if not cap.isOpened():
                raise RuntimeError("打不开摄像头" if path is None else f"打不开视频 {path.name}")
            pack, net = self.net()
            hm = self.model(2 * net["views"][net["input"]]["H"])
            n, t_start, last = 0, time.time(), []
            edge = lv.get("mode") == "edge"
            if edge:
                self._edge_begin()
            while not lv["stop"]:
                ok, img = cap.read()
                if not ok:
                    if path is None:
                        raise RuntimeError("摄像头读帧失败")
                    cap.set(cv2.CAP_PROP_POS_FRAMES, 0); continue
                t0 = time.time()
                pre = hm.preprocess(img)
                if edge:
                    n += 1; last = (last + [time.time()])[-10:]
                    self._edge_frame(img, pre, net, hm, t0, n, last, t_start)
                    continue
                with self.lock:
                    L = self.L()
                    if L.reg_rd(R_OWNER) & 1:
                        frame = img.copy()
                        cv2.putText(frame, "NPU owned by Linux - paused", (10, 30), cv2.FONT_HERSHEY_SIMPLEX, 0.8, (0, 0, 255), 2)
                        self._live_frame(frame); time.sleep(0.3); continue
                    t1 = time.time(); L.write(net["views"][net["input"]]["base"], pre.q.tobytes())
                    t2 = time.time(); err, cyc, _ = Y.npu_run(L, 0, net["last_layer"], timeout=10, perf=False)
                    t3 = time.time()
                    heads = {k: Y.read_view(L, net["views"][k]).reshape(hm.head_shapes()[k]) for k in net["heads"]}
                    t4 = time.time()
                dets = [d for d in hm.postprocess(heads, pre.meta) if d["score"] >= lv["thr"]]
                frame = draw_dets(img, dets, lv["thr"])
                n += 1; last = (last + [time.time()])[-10:]
                fps = (len(last) - 1) / (last[-1] - last[0]) if len(last) > 1 else 0.0
                txt = f"RISC-V SoC NPU  {cyc / F_CLK * 1e3:.1f} ms/frame  |  end-to-end {fps:.1f} fps  |  {len(dets)} objects"
                draw_banner(frame, txt)
                self._live_frame(frame)
                lv["stats"] = {"frames": n, "fps": round(fps, 2), "npu_ms": round(cyc / F_CLK * 1e3, 2), "err": err,
                               "objects": len(dets), "pre_ms": round((t1 - t0) * 1e3, 1), "upload_ms": round((t2 - t1) * 1e3, 1),
                               "run_ms": round((t3 - t2) * 1e3, 1), "readback_ms": round((t4 - t3) * 1e3, 1),
                               "post_ms": round((time.time() - t4) * 1e3, 1), "seconds": round(time.time() - t_start, 1),
                               "classes": sorted({d["class_name"] for d in dets})}
            cap.release()
        except Exception as e:
            lv["error"] = f"{type(e).__name__}: {e}"
        if lv.get("mode") == "edge":
            self._edge_end()
        lv["running"] = False

    # ------------------------------------------------------------ Linux edge mode (mailbox protocol of npuctl edge)
    MBOX = 0x0F200000

    def _mb_write_pc_line(self, req, thr, ratio, stop):
        """Line 0 (words 0-7), the PC's line: request, threshold x1000, ratio (float bits), stop. Whole 32 bytes."""
        rb = struct.unpack("<I", struct.pack("<f", ratio))[0]
        with self.lock:
            self.L().write(self.MBOX, struct.pack("<8I", req & 0xFFFFFFFF, int(thr * 1000), rb, stop, 0, 0, 0, 0))

    def _mb_read(self, word, n):
        """Words [word, word+n) read as whole 32-byte lines (v5proto READ: 32-byte aligned address and length)."""
        lo, hi = word // 8 * 8, (word + n + 7) // 8 * 8
        with self.lock:
            v = struct.unpack(f"<{hi - lo}I", self.L().read(self.MBOX + 4 * lo, 4 * (hi - lo)))
        return v[word - lo:word - lo + n]

    def _retry(self, fn, timeout=5.0):
        """Host DMA answers busy while Linux owns the NPU (a frame in progress): retry until released."""
        t_end = time.time() + timeout
        while True:
            try:
                return fn()
            except Exception as e:
                if time.time() > t_end or "busy" not in str(e):
                    raise
                time.sleep(0.005)

    def _edge_begin(self):
        c = self.console
        self.edge_seq, self.edge_args = 0, (0.3, 1.0)
        self._retry(lambda: self._mb_write_pc_line(0, 0.3, 1.0, 0))
        p = c.pos()
        c.write(b"/tmp/n edge 3\r")
        if c.wait_text(p, "EDGE ready", 10) is None:
            raise RuntimeError("Linux 没有启动 edge 服务（先在 Linux 页部署 npuctl）")


    def _edge_end(self):
        try:
            self._retry(lambda: self._mb_write_pc_line(self.edge_seq, *self.edge_args, 1), 3)
            if self.console.wait_text(self.console.pos() - 4096, "EDGE_END", 5) is None:
                self.console.write(b"\x03")
        except Exception:
            self.console.write(b"\x03")

    def _edge_frame(self, img, pre, net, hm, t0, n, last, t_start):
        import cv2
        import host_api
        lv = self.live
        ratio = pre.meta["ratio"]
        t1 = time.time()
        def upload():
            with self.lock:
                self.L().write(net["views"][net["input"]]["base"], pre.q.tobytes())
        self._retry(upload)
        self.edge_seq = (self.edge_seq + 1) & 0xFFFFFFFF
        self.edge_args = (lv["thr"], ratio)
        self._retry(lambda: self._mb_write_pc_line(self.edge_seq, lv["thr"], ratio, 0))
        t2 = time.time()
        while True:
            ack = self._retry(lambda: self._mb_read(9, 1))[0]
            if ack == self.edge_seq:
                break
            if time.time() - t2 > 5:
                raise RuntimeError("Linux edge 服务 5 s 没有应答")
            time.sleep(0.003)
        t3 = time.time()
        res = self._retry(lambda: self._mb_read(10, 6))
        cnt, cyc, dec_us, frames, alert = res[1], res[2], res[3], res[4], res[5]
        raw = self._retry(lambda: self._mb_read(16, 6 * cnt)) if cnt else []
        h, w = img.shape[:2]
        dets = []
        for i in range(cnt):
            cl, sc, x1, y1, x2, y2 = raw[6 * i:6 * i + 6]
            s32 = lambda v: (v ^ 0x80000000) - 0x80000000
            box = [s32(x1) / 10, s32(y1) / 10, s32(x2) / 10, s32(y2) / 10]
            dets.append({"class_index": cl, "class_name": host_api.COCO_NAMES[cl], "score": sc / 10000, "bbox_xyxy": box,
                         "clipped_xyxy": [min(max(box[0], 0), w), min(max(box[1], 0), h), min(max(box[2], 0), w), min(max(box[3], 0), h)]})
        frame = draw_dets(img, dets, 0.0)
        fps = (len(last) - 1) / (last[-1] - last[0]) if len(last) > 1 else 0.0
        persons = sum(d["class_index"] == 0 for d in dets)
        txt = f"Linux on RISC-V decides | NPU {cyc / F_CLK * 1e3:.1f} ms | CPU decode {dec_us / 1000:.1f} ms | {fps:.1f} fps | persons {persons}"
        draw_banner(frame, txt, (60, 20, 90))
        if alert:
            draw_banner(frame, f"ALERT from Linux: {persons} persons", (0, 0, 200), bottom=True)
        self._live_frame(frame)
        lv["stats"] = {"frames": n, "fps": round(fps, 2), "npu_ms": round(cyc / F_CLK * 1e3, 2), "objects": cnt, "mode": "edge",
                       "linux_frames": frames, "cpu_decode_ms": round(dec_us / 1000, 1), "alert": bool(alert), "persons": persons,
                       "pre_ms": round((t1 - t0) * 1e3, 1), "upload_ms": round((t2 - t1) * 1e3, 1),
                       "linux_ms": round((t3 - t2) * 1e3, 1), "readback_ms": round((time.time() - t3) * 1e3, 1),
                       "post_ms": 0.0, "seconds": round(time.time() - t_start, 1), "classes": sorted({d["class_name"] for d in dets})}

    # ------------------------------------------------------------ NPU vs RISC-V CPU on one layer
    def linux_bench(self, console, layer, img_path):
        _, net = self.net()
        data, info = bench_pack(self.a.pack_dir, None, net, layer)
        q, meta, h, w, hm, gd, net, _ = self._prep(img_path)
        with self.lock:
            L = self.L()
            if L.reg_rd(R_OWNER) & 1:
                raise RuntimeError("Linux 已经占用 NPU，请先在终端执行 /tmp/n release")
            L.write(net["views"][net["input"]]["base"], q.tobytes())
        console.put_file(data, f"/tmp/l{layer}.bin")
        out = console.run(f"/tmp/n claim >/dev/null && /tmp/n bench /tmp/l{layer}.bin; /tmp/n release >/dev/null", "BX_END", 180)
        r = {"info": info, "image": Path(img_path).name}
        for ln in out.splitlines():
            if ln.startswith("BENCH "):
                for kv in ln[6:].split():
                    if "=" in kv:
                        k_, v_ = kv.split("=", 1)
                        try:
                            r[k_] = float(v_) if any(ch in v_ for ch in ".e") or v_.lstrip("-").isdigit() else v_
                        except ValueError:
                            r[k_] = v_
                r["identical"] = r.get("identical") or "IDENTICAL" in ln
        if "cpu_ms" not in r:
            raise RuntimeError("Linux 端 bench 失败：" + out.strip()[-300:])
        return r

    def _live_frame(self, frame):
        import cv2
        ok, jpg = cv2.imencode(".jpg", frame, [cv2.IMWRITE_JPEG_QUALITY, 80])
        if ok:
            self.live["frame"] = jpg.tobytes(); self.live["seq"] += 1


# ---------------------------------------------------------------- HTTP
def make_handler(board, console, upload_dir, cmrun=None, lboot=None, local_console=None):
    class H(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            pass

        def _send(self, code, body, ctype="application/json; charset=utf-8"):
            if not isinstance(body, (bytes, bytearray)):
                body = json.dumps(body, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def _body(self):
            n = int(self.headers.get("Content-Length") or 0)
            if n > 32 << 20:
                raise ValueError("request too large")
            return self.rfile.read(n)

        def _api(self, fn):
            try:
                self._send(200, fn())
            except Exception as e:
                if isinstance(e, OSError) or "pcap" in str(e) or "timeout" in str(e).lower():
                    board.link = None                    # reopen the Ethernet link on the next request
                self._send(500, {"error": f"{type(e).__name__}: {e}", "trace": traceback.format_exc(limit=3)})

        def do_GET(self):
            u = urlparse(self.path); q = parse_qs(u.query)
            if u.path == "/":
                return self._send(200, (HERE / "index.html").read_bytes(), "text/html; charset=utf-8")
            if u.path in ("/xterm.js", "/xterm.css"):
                kind = "text/javascript; charset=utf-8" if u.path.endswith(".js") else "text/css; charset=utf-8"
                return self._send(200, (HERE / u.path[1:]).read_bytes(), kind)
            if u.path == "/competition-logo.png":
                return self._send(200, (HERE / "competition-logo.png").read_bytes(), "image/png")
            if u.path == "/coremark.json":                # board CoreMark records for the "CPU 跑分" page
                return self._send(200, (HERE / "coremark.json").read_bytes())
            if u.path == "/api/status":
                def st():
                    r = board.status(model=q.get("model", ["0"])[0] == "1")
                    r["tty"] = "none" if console is None else ("error: " + console.err if console.err else console.mode())
                    r["cmrun_running"] = bool(cmrun and cmrun.st["running"])
                    r["linuxboot_running"] = bool(lboot and lboot.st["running"])
                    return r
                return self._api(st)
            if u.path == "/api/job":
                return self._send(200, board.job)
            if u.path == "/api/photos":
                return self._api(lambda: {"photos": board.photos()[1]})
            if u.path.startswith("/photo/"):
                d = board.photos()[0]; name = Path(u.path[7:]).name
                p = d / name if (d / name).is_file() else upload_dir / name
                if not p.is_file():
                    return self._send(404, {"error": "no such photo"})
                return self._send(200, p.read_bytes(), mimetypes.guess_type(name)[0] or "application/octet-stream")
            if u.path == "/api/linuxboot":
                if lboot is None:
                    return self._send(200, {"state": "unavailable", "message": "没有连接串口（--tty）"})
                return self._send(200, lboot.st)
            if u.path == "/api/cmrun":
                if cmrun is None:
                    return self._send(200, {"state": "unavailable", "message": "没有连接串口（--tty）", "history": []})
                return self._send(200, dict(cmrun.st, history=list(cmrun.history)))
            if u.path == "/api/live":
                lv = board.live
                return self._send(200, {"running": lv["running"], "stats": lv["stats"], "error": lv["error"],
                                        "sources": board.live_sources()})
            if u.path == "/live.mjpg":
                self.send_response(200)
                self.send_header("Content-Type", "multipart/x-mixed-replace; boundary=frame")
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                seq = -1
                try:
                    while True:
                        lv = board.live
                        if lv["seq"] != seq and lv["frame"]:
                            seq, jpg = lv["seq"], lv["frame"]
                            self.wfile.write(b"--frame\r\nContent-Type: image/jpeg\r\nContent-Length: " +
                                             str(len(jpg)).encode() + b"\r\n\r\n" + jpg + b"\r\n")
                            self.wfile.flush()
                        elif not lv["running"]:
                            return
                        time.sleep(0.03)
                except (ConnectionError, OSError):
                    return
            if u.path == "/api/local/rx":
                if local_console is None:
                    return self._send(200, {"pos": 0, "data": "", "error": "本地终端未启用"})
                end, d = local_console.read_since(int(q.get("pos", ["0"])[0]), 0.5)
                return self._send(200, {"pos": end, "data": base64.b64encode(d).decode(), "error": local_console.err})
            if u.path == "/api/tty/rx":
                if console is None:
                    return self._send(200, {"pos": 0, "data": "", "error": "no --tty given"})
                end, d = console.read_since(int(q.get("pos", ["0"])[0]), 1.0)
                return self._send(200, {"pos": end, "data": base64.b64encode(d).decode(), "error": console.err})
            self._send(404, {"error": "not found"})

        def do_POST(self):
            u = urlparse(self.path); q = parse_qs(u.query)
            if u.path in ("/api/local/start", "/api/local/restart", "/api/local/tx", "/api/local/resize"):
                if local_console is None:
                    return self._send(400, {"error": "本地终端未启用"})
                if u.path == "/api/local/resize":
                    return self._api(lambda: local_console.resize(int(q.get("cols", ["100"])[0]), int(q.get("rows", ["28"])[0])))
                if u.path == "/api/local/restart":
                    local_console.close()
                    return self._api(local_console.start)
                if u.path == "/api/local/start":
                    return self._api(local_console.start)
                return self._api(lambda: (local_console.write(self._body()), {"ok": True})[1])
            if u.path == "/api/linuxboot/start":
                if lboot is None:
                    return self._send(400, {"error": "没有连接串口（启动时加 --tty COM3）"})
                if cmrun is not None and cmrun.st["running"]:
                    return self._send(409, {"error": "跑分进行中"})
                return self._api(lambda: (lboot.start(q.get("deploy", ["1"])[0] == "1"), {"ok": True})[1])
            if u.path == "/api/cmrun/start" and lboot is not None and lboot.st["running"]:
                return self._send(409, {"error": "Linux 启动进行中"})
            if u.path == "/api/cmrun/start":
                if cmrun is None:
                    return self._send(400, {"error": "没有连接串口（启动时加 --tty COM3）"})
                return self._api(lambda: (cmrun.start(), {"ok": True})[1])
            if u.path == "/api/tty/tx" and any(j is not None and j.st["running"] for j in (cmrun, lboot)):
                return self._send(409, {"error": "跑分或 Linux 启动进行中，终端暂不接受输入"})
            if u.path == "/api/tty/tx":
                if console is None:
                    return self._send(400, {"error": "no --tty given"})
                return self._api(lambda: (console.write(self._body()), {"ok": True})[1])
            if u.path == "/api/live/start":
                return self._api(lambda: board.live_start(q.get("src", ["camera"])[0], float(q.get("thr", ["0.3"])[0]),
                                                          q.get("mode", ["pc"])[0]))
            if u.path == "/api/live/stop":
                board.live["stop"] = True
                return self._send(200, {"ok": True})
            if u.path in ("/api/linux/deploy", "/api/linux/infer") and console is None:
                return self._send(400, {"error": "没有连接 Linux 终端（启动时加 --tty COM3）"})
            if u.path == "/api/linux/bench":
                if console is None:
                    return self._send(400, {"error": "没有连接 Linux 终端（启动时加 --tty COM3）"})
                photo = q.get("photo", [None])[0] or board.photos()[1][0]
                return self._api(lambda: board.linux_bench(console, int(q.get("layer", ["1"])[0]), board.photos()[0] / Path(photo).name))
            if u.path == "/api/linux/deploy":
                return self._api(lambda: board.linux_deploy(console))
            if u.path == "/api/linux/infer":
                thr = float(q.get("thr", ["0.3"])[0])
                if "photo" in q:
                    p = board.photos()[0] / Path(q["photo"][0]).name
                else:
                    name = Path(q.get("name", ["upload.jpg"])[0]).name
                    p = upload_dir / f"{time.strftime('%H%M%S')}_{name}"
                    p.write_bytes(self._body())
                return self._api(lambda: board.linux_infer(console, p, thr))
            if u.path == "/api/netload":
                return self._api(lambda: (board.netload(q["pack"][0]), {"ok": True})[1])
            if u.path == "/api/infer":
                thr = float(q.get("thr", ["0.3"])[0]); verify = q.get("verify", ["1"])[0] == "1"
                if "photo" in q:
                    p = board.photos()[0] / Path(q["photo"][0]).name
                else:                                    # raw image bytes in the body
                    name = Path(q.get("name", ["upload.jpg"])[0]).name
                    p = upload_dir / f"{time.strftime('%H%M%S')}_{name}"
                    p.write_bytes(self._body())
                return self._api(lambda: board.infer(p, thr, verify))
            self._send(404, {"error": "not found"})
    return H


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--pack-dir", type=Path, default=HERE if (HERE / "yolo_host.py").is_file() else None,
                    help="board_pack_eth_v2_fast directory (yolo_host.py, v5proto.py, sw/, net_pack*, demo*)")
    ap.add_argument("--port", default="udpraw:192.168.1.11:5005", help="board link, as yolo_host.py --port")
    ap.add_argument("--pack", default="net_pack_320")
    ap.add_argument("--tty", help="Linux console: COMx (pyserial, 115200) or tcp:HOST:PORT")
    ap.add_argument("--baud", type=int, default=115200)
    assets = HERE.parents[2] / "release-assets-v1.0"
    ap.add_argument("--cmrun-blob", type=Path,
                    default=next((p for p in (HERE / "cmrun.bin", assets / "firmware/cmrun.bin") if p.is_file()), HERE / "cmrun.bin"),
                    help="bare-metal CoreMark image (cmrun.bin)")
    ap.add_argument("--cmrun-dtb", type=Path,
                    default=next((p for p in (HERE / "riscvcpu-mmu-256m-hz100.dtb", assets / "firmware/riscvcpu-mmu-256m-hz100.dtb") if p.is_file()), HERE / "riscvcpu-mmu-256m-hz100.dtb"),
                    help="any valid DTB: rvmon 'B' insists on one, the cmrun blob ignores it")
    ap.add_argument("--linux-dir", type=Path,
                    default=next((p for p in (HERE / "linux", assets / "linux") if (p / "Image-hz100").is_file()), HERE / "linux"),
                    help="fw_jump.bin, Image-hz100, riscvcpu-mmu-256m-npu-fifo128.dtb for the 'start Linux' button")
    ap.add_argument("--npuctl", type=Path,
                    default=next((p for p in (HERE / "npuctl", HERE.parent / "npuctl", assets / "firmware/npuctl") if p.is_file()), None),
                    help="Linux npuctl binary (with watch/detect) that the UI copies to /tmp/n over the console")
    ap.add_argument("--host", default="127.0.0.1"); ap.add_argument("--http", type=int, default=8080)
    ap.add_argument("--timeout", type=float, default=1.0); ap.add_argument("--udp-local", type=int, default=5006)
    ap.add_argument("--raw-dev", default=r"\Device\NPF_{F642E530-DD95-44EE-AC31-AF2B6E00B1EB}")
    ap.add_argument("--raw-src-mac", default="FC-5C-EE-DB-16-09"); ap.add_argument("--raw-src-ip", default="192.168.1.100")
    ap.add_argument("--raw-dst-mac", default="02-00-00-56-35-01")
    a = ap.parse_args()
    if a.pack_dir is None or not (a.pack_dir / "yolo_host.py").is_file():
        raise SystemExit("--pack-dir must point at the board pack (yolo_host.py not found)")
    a.pack_dir = a.pack_dir.resolve()
    board = Board(a)
    console = Console(a.tty, a.baud) if a.tty else None
    board.console = console
    up = a.pack_dir / "results" / "webui_uploads"; up.mkdir(parents=True, exist_ok=True)
    cmrun = CmRun(console, a.cmrun_blob, a.cmrun_dtb, a.pack_dir / "results") if console else None
    lboot = LinuxBoot(console, a.linux_dir, board) if console else None
    local_console = LocalConsole(a)
    atexit.register(local_console.close)
    srv = ThreadingHTTPServer((a.host, a.http), make_handler(board, console, up, cmrun, lboot, local_console))
    print(f"NPU web UI: http://{a.host}:{a.http}  (board {a.port}, console {a.tty or 'none'}, "
          f"opencv {'yes' if board.cv2 else 'no: demo photos only'})", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
