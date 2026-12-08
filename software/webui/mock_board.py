"""TEST ONLY: a software stand-in for the board, to exercise npu_webui.py without hardware.

    python mock_board.py --pack-dir <board_pack_eth_v2_fast> [--udp 5005] [--tty-port 7000]
    python npu_webui.py --pack-dir <pack> --port udp:127.0.0.1:5005 --udp-local 5007 --tty tcp:127.0.0.1:7000

UDP: answers v5proto PING / REGRD / REGWR / WRITE / READ / DDRCRC from a sparse memory. An NPU start
(REGWR 0x100 = 1) does not compute anything: if the input view holds a pack vector's input_q.bin, the mock copies
that vector's golden head tensors into the head views (so the UI shows the reference boxes), and reports a fixed
cycle count. OWNER (0x1C0) can be toggled with the console command `claim` / `release`.
TCP: a tiny fake shell (echo, `ls`, `uname -a`, `claim`, `release`) standing in for the Linux serial console."""
import argparse
import json
import time
import re
import socket
import struct
import sys
import threading
import zlib
from pathlib import Path

import numpy as np

SYNC = b"\xA5\x5A"
PING, WRITE, READ, REGRD, REGWR, DDRCRC = 0x01, 0x02, 0x03, 0x05, 0x06, 0x08


class Mem:
    def __init__(self):
        self.pages = {}

    def write(self, a, b):
        for i, x in enumerate(b):
            p = self.pages.setdefault((a + i) >> 12, bytearray(4096)); p[(a + i) & 0xFFF] = x

    def read(self, a, n):
        out = bytearray(n)
        for i in range(n):
            p = self.pages.get((a + i) >> 12)
            if p is not None:
                out[i] = p[(a + i) & 0xFFF]
        return bytes(out)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pack-dir", type=Path, required=True)
    ap.add_argument("--udp", type=int, default=5005); ap.add_argument("--tty-port", type=int, default=7000)
    ap.add_argument("--start", choices=("linux", "rvmon"), default="linux", help="console starts in the Linux shell or rvmon")
    ap.add_argument("--nak-block", type=int, default=-1, help="rvmon: answer N once for this block number of the first load")
    ap.add_argument("--cm-trap", action="store_true", help="rvmon: the cmrun blob reports a CoreMark trap")
    a = ap.parse_args()
    mem, regs = Mem(), {0x00: 0x56354841, 0x1C4: 0x4C4E4531, 0x1C0: 0, 0x110: 0, 0x118: 0}
    packs = [json.loads((p / "net.json").read_text(encoding="utf-8")) | {"_dir": p}
             for p in (a.pack_dir / "net_pack", a.pack_dir / "net_pack_320") if (p / "net.json").is_file()]

    def npu_start():
        for net in packs:
            v = net["views"][net["input"]]
            n = v["H"] * v["W"] * v["C"]
            got = mem.read(v["base"], n)
            for d in (net["_dir"] / "vectors").iterdir():
                f = d / "input_q.bin"
                if f.is_file() and f.stat().st_size == n and f.read_bytes() == got:
                    for h in net["heads"]:
                        hv = net["views"][h]
                        g = np.fromfile(d / f"{h}.bin", np.int8)[:hv["H"] * hv["W"] * hv["C"]].reshape(-1, hv["C"])
                        for pix in range(g.shape[0]):
                            mem.write(hv["base"] + pix * hv["stride"], g[pix].tobytes())
                    print(f"mock NPU: input = vector {d.name}, golden heads written", flush=True)
                    regs[0x110], regs[0x118] = 2, 2_400_000
                    return
        print("mock NPU: input matches no vector, heads unchanged", flush=True)
        regs[0x110], regs[0x118] = 2, 2_400_000

    def resp(cmd, tag, status, value, payload=b""):
        body = struct.pack("<BBBI", cmd | 0x80, tag, status, value) + payload
        return SYNC + body + struct.pack("<I", zlib.crc32(body) & 0xFFFFFFFF)

    def udp():
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(("127.0.0.1", a.udp))
        while True:
            d, src = s.recvfrom(4096)
            if d[:2] != SYNC:
                continue
            cmd, tag, addr, n = struct.unpack_from("<BBII", d, 2)
            pay = d[12:-4]
            host_busy = regs[0x1C0] & 1 and cmd in (WRITE, READ, DDRCRC)
            if host_busy:
                out = resp(cmd, tag, 5, 0)
            elif cmd == PING:
                out = resp(cmd, tag, 0, regs[0])
            elif cmd == REGRD:
                out = resp(cmd, tag, 0, regs.get(addr, 0))
            elif cmd == REGWR:
                v, = struct.unpack("<I", pay[:4]); regs[addr] = v
                if addr == 0x100 and v & 1:
                    regs[0x110] = 1; npu_start()
                out = resp(cmd, tag, 0, 0)
            elif cmd == WRITE:
                mem.write(addr, pay); out = resp(cmd, tag, 0, 0)
            elif cmd in (READ, DDRCRC) and (addr % 32 or n % 32):
                out = resp(cmd, tag, 3, 0)                   # the board's bad_addr_len for unaligned DDR reads
            elif cmd == READ:
                out = resp(cmd, tag, 0, n, mem.read(addr, n))
            elif cmd == DDRCRC:
                out = resp(cmd, tag, 0, zlib.crc32(mem.read(addr, n)) & 0xFFFFFFFF)
            else:
                out = resp(cmd, tag, 2, 0)
            s.sendto(out, src)

    files = {}

    conn = {"c": None}

    def mock_dets(thr):
        sys.path[:0] = [str(a.pack_dir), str(a.pack_dir / "sw")]
        import types
        sys.modules.setdefault("cv2", types.ModuleType("cv2"))
        import host_api
        net = packs[-1]
        hm = host_api.HostModel(size=2 * net["views"][net["input"]]["H"])
        heads = {}
        for h in net["heads"]:
            v = net["views"][h]
            raw = np.frombuffer(mem.read(v["base"], v["H"] * v["W"] * v["stride"]), np.int8).reshape(-1, v["stride"])
            heads[h] = raw[:, :v["C"]].reshape(hm.head_shapes()[h])
        return [d for d in hm.postprocess(heads, {"ratio": 1.0, "orig_hw": (1, 1), "size": hm.size}) if d["score"] >= thr]

    def edge_service(alert):
        """Stand-in for `npuctl edge`: same mailbox protocol (NPU 0x0F20_0000), decode with host_api."""
        MB = 0x0F200000
        rd32 = lambda w: struct.unpack("<I", mem.read(MB + 4 * w, 4))[0]
        wr32 = lambda w, v: mem.write(MB + 4 * w, struct.pack("<I", v & 0xFFFFFFFF))
        wr32(9, rd32(0)); wr32(8, 0x45444745)
        conn["c"].sendall(f"EDGE ready: mailbox NPU {MB:08x}, alert at {alert} persons (mock)\r\n".encode())
        frames = 0
        while not rd32(3) and not conn.get("edge_stop"):
            req = rd32(0)
            if req == rd32(9):
                time.sleep(0.002); continue
            thr = rd32(1) / 1000 or 0.3
            ratio = struct.unpack("<f", struct.pack("<I", rd32(2)))[0] or 1.0
            npu_start()
            dets = mock_dets(thr)[:64]
            for i, d in enumerate(dets):
                x1, y1, x2, y2 = (int(v / ratio * 10) for v in d["bbox_xyxy"])
                mem.write(MB + 4 * (16 + 6 * i), struct.pack("<6I", d["class_index"], int(d["score"] * 10000),
                                                             x1 & 0xFFFFFFFF, y1 & 0xFFFFFFFF, x2 & 0xFFFFFFFF, y2 & 0xFFFFFFFF))
            persons = sum(d["class_index"] == 0 for d in dets)
            frames += 1
            for w_, v in ((11, len(dets)), (12, regs[0x118]), (13, 12300), (14, frames), (15, int(persons >= alert)), (10, req)):
                wr32(w_, v)
            wr32(9, req)
            conn["c"].sendall(f"[frame {frames:4d}] {len(dets)} objects | NPU 25.6 ms | CPU decode 12.3 ms (mock)\r\n".encode())
        wr32(8, 0)
        conn["c"].sendall(f"EDGE stopped: {frames} frames\r\nEDGE_END\r\n# ".encode())

    def detect(thr, ratio, run):
        """Stand-in for `npuctl detect`: decode the head views in mock memory with the pack's host_api."""
        if run:
            npu_start()
        sys.path[:0] = [str(a.pack_dir), str(a.pack_dir / "sw")]
        import types
        sys.modules.setdefault("cv2", types.ModuleType("cv2"))
        import host_api
        net = packs[-1]
        hm = host_api.HostModel(size=2 * net["views"][net["input"]]["H"])
        heads = {}
        for h in net["heads"]:
            v = net["views"][h]
            raw = np.frombuffer(mem.read(v["base"], v["H"] * v["W"] * v["stride"]), np.int8).reshape(-1, v["stride"])
            heads[h] = raw[:, :v["C"]].reshape(hm.head_shapes()[h])
        dets = [d for d in hm.postprocess(heads, {"ratio": 1.0, "orig_hw": (1, 1), "size": hm.size}) if d["score"] >= thr]
        out = [f"DET {d['class_name']:<14} {d['score']:.3f}  box " + " ".join(f"{x / ratio:.1f}" for x in d["bbox_xyxy"]) +
               f"  c{d['class_index']}" for d in dets]
        out.append(f"DETECT n={len(dets)} thr={thr:.2f} size={hm.size} npu {regs[0x118] / 93750.0:.2f} ms ({regs[0x118]} cyc) "
                   f"wall 81.0 ms, decode+nms on CPU 12.3 ms")
        out.append("DETECT_END")
        return "\r\n".join(out)

    def run1(cmd):
        """One simple command (no pipes except the deploy decode line) -> (output, ok)."""
        import gzip, hashlib, base64 as b64m
        cmd = cmd.replace(">/dev/null", "").strip()
        w = cmd.split()
        if not w:
            return "", True
        if w[0] == "echo":
            return " ".join(w[1:]).replace("''", ""), True
        if w[0] in ("stty", "rm", "chmod"):
            return "", True
        if cmd.startswith("base64 -d"):
            src, dst = w[2], cmd.split(">")[1].split("&&")[0].strip()
            files[dst] = gzip.decompress(b64m.b64decode(b"".join(files[src].split())))
            return "", True
        if w[0] == "md5sum":
            return (f"{hashlib.md5(files[w[1]]).hexdigest()}  {w[1]}", True) if w[1] in files else (f"md5sum: {w[1]}: No such file", False)
        if w[0] == "/tmp/n":
            if "/tmp/n" not in files:
                return "sh: /tmp/n: not found", False
            if w[1] == "claim":
                regs[0x1C0] = 1; return "owner LINUX", True
            if w[1] == "release":
                regs[0x1C0] = 0; return "owner HOST", True
            if w[1] == "detect":
                run = not (len(w) > 4 and w[4] == "norun")
                if run and not regs[0x1C0] & 1:
                    return "Linux does not own the NPU (npuctl claim)", False
                return detect(float(w[2]) if len(w) > 2 else 0.3, float(w[3]) if len(w) > 3 else 1.0, run), True
            if w[1] == "bench":
                if not regs[0x1C0] & 1:
                    return "Linux does not own the NPU (npuctl claim)", False
                return ("BENCH layer=1 name=backbone.backbone.stem.conv type=standard in=160x160x12 out=160x160x16 k=3 stride=1 macs=44236800\r\n"
                        "BENCH cpu_ms=3120.50 cpu_cyc_per_mac=7.05 npu_cyc=262500 npu_ms=2.800 npu_wall_ms=3.10 speedup=1114.5\r\n"
                        "BENCH compare=409600_bytes mismatch=0 first_bad=-1 IDENTICAL\r\n"
                        "BENCH net_macs=309203200 est_cpu_net_s=21.8\r\nBENCH_END  (mock numbers)"), True
            if w[1] == "edge":
                conn["edge_stop"] = False
                threading.Thread(target=edge_service, args=(int(w[2]) if len(w) > 2 else 3,), daemon=True).start()
                return "", True
            if w[1] == "probe":
                return f"id 56354841 integ 4c4e4531 owner {'LINUX' if regs[0x1C0] & 1 else 'HOST'} win_err 0", True
        if cmd in ("ls", "ls /"):
            return "bin  dev  etc  proc  root  sys  tmp  usr", True
        if cmd == "uname -a":
            return "Linux riscvcpu 6.18.7 #1 riscv32 GNU/Linux", True
        return f"sh: {w[0]}: not found", False

    def run_line(line):
        outs = []
        for part in line.split(";"):
            ok = True
            for sub in part.split("&&"):
                if not ok:
                    break
                o, ok = run1(sub)
                if o:
                    outs.append(o)
        return "\r\n".join(outs)

    def monitor(c):
        """rvmon stand-in: L/B protocol of firmware/linux/rvmon.c and the cmrun console output (docs/soc/cmrun.md)."""
        buf = bytearray()
        naks = {"left": 1 if a.nak_block >= 0 else 0}

        def take(n):
            while len(buf) < n:
                d = c.recv(65536)
                if not d:
                    raise ConnectionError
                buf.extend(d)
            out = bytes(buf[:n]); del buf[:n]; return out

        def say(s):
            c.sendall(s.encode())
        say("\nRVMON 1 riscvcpu Linux SoC\nD2 PASS cap=1073741824 fill=58 store=35 uload=45\nMON>\n")
        verified = {}
        run = 0
        while True:
            ch = take(1)
            if ch == b"L":
                addr, n, crc = struct.unpack("<3I", take(12))
                if addr < 0xC0000000 or addr + n > 0xD0000000:
                    say("ERR range\nMON>\n"); continue
                say("OK\n")
                data, blk_no = bytearray(), 0
                while len(data) < n:
                    m = min(1024, n - len(data))
                    blk, bc = take(m), struct.unpack("<I", take(4))[0]
                    if zlib.crc32(blk) & 0xFFFFFFFF != bc or (blk_no == a.nak_block and naks["left"]):
                        naks["left"] = 0; say("N\n"); continue
                    data += blk; blk_no += 1; say("K\n")
                    time.sleep(0.004)
                got = zlib.crc32(data) & 0xFFFFFFFF
                verified[addr] = len(data)
                say((f"DONE {got:08x}\n" if got == crc else f"ERR crc {got:08x}\n") + "MON>\n")
            elif ch == b"S":
                div, = struct.unpack("<I", take(4))
                say(f"OK {div}\n")
                say("S OK\nMON>\n" if take(1) == b"Y" else "S REVERT\nMON>\n")
            elif ch == b"B":
                entry, dtb = struct.unpack("<2I", take(8))
                if entry not in verified or dtb not in verified:
                    say("ERR not verified\nMON>\n"); continue
                say(f"BOOT entry={entry:08x} dtb={dtb:08x}\n")
                if entry == 0xCFC00000:                      # mock Linux boot: OpenSBI, kernel log, getty, then the shell
                    time.sleep(0.5)
                    say("\r\nOpenSBI v1.5 (mock)\r\n[    0.000000] Linux version 6.18.7 (mock) riscv32\r\n")
                    time.sleep(2)
                    say("[    8.020569] Run /init as init process\r\nStarting network: FAIL\r\n\r\nriscvcpu RV32IMA Sv32 Linux\r\nriscvcpu login: ")
                    while b"\r" not in buf and b"\n" not in buf:
                        d = c.recv(4096)
                        if not d:
                            return
                        buf.extend(d)
                    buf.clear()
                    return shell(c)
                run += 1
                say("CMRUN START cm_bytes=24156 rvmon_bytes=8192\nCMRUN COPY OK\n")
                if a.cm_trap:
                    say("CMRUN TRAP mcause=00000002 mepc=80000044 mtval=c0001073\n")
                else:
                    say("V2_BOOT iterations=6000 clock_hz=100000000 diag=1 port=cmrun-uart\n")
                    time.sleep(3)
                    cyc = 1428000000 + 1234 * run
                    cm = 6000 * 10 ** 12 // cyc
                    say("2K performance run parameters for coremark.\nCoreMark Size    : 666\n"
                        f"Total ticks      : {cyc}\nIterations       : 6000\n"
                        "Compiler version : GCC15.2.0\nCompiler flags   : -O2 -finline-limit=200 (mock)\n"
                        "Memory location  : STATIC shared executable RAM\nseedcrc          : 0xe9f5\n[0]crclist       : 0xe714\n"
                        "[0]crcmatrix     : 0x1fd7\n[0]crcstate      : 0x8e3a\n[0]crcfinal      : 0xa14c\n"
                        "Correct operation validated. See README.md for run and reporting rules.\n"
                        f"CMRUN_COUNTS cycles={cyc} retired=1450000000 clock_cycles={cyc}\n"
                        f"CMRUN_METRICS cm_mhz_u6={cm} cm_s_u3={cm // 10} ipc_u6={1450000000 * 1000000 // cyc} cpi_u6={cyc * 1000000 // 1450000000} elapsed_ms={cyc // 100000}\n"
                        "CMRUN_CRC crc_ok=1 formal_duration=1\n"
                        "CMRUN_STACK used=416 margin=1376\nCMRUN_END status=MEASURED_VALID\n"
                        "CMRUN RESUME\n")
                say("CMRUN STUBSTACK used=192 limit=4096\nCMRUN RESTORE OK, rvmon restart\n")
                time.sleep(0.5)
                verified.clear()
                say("\nRVMON 1 riscvcpu Linux SoC\nD2 PASS cap=1073741824 fill=58 store=35 uload=45\nMON>\n")
            elif ch in (b"\n", b"\r", b"?"):
                say("commands: L V B S t e\nMON>\n")

    def shell(c):
        conn["c"] = c
        c.sendall(b"\r\nWelcome to mock Linux\r\n# ")
        line, pend = b"", b""
        while True:
            d = pend or c.recv(4096); pend = b""
            if not d:
                return
            i = 0
            while i < len(d):
                ch = d[i:i + 1]; i += 1
                if ch in (b"\r", b"\n"):
                    cmd = line.decode(errors="replace").strip(); line = b""
                    c.sendall(b"\r\n")
                    m = re.search(r"head -c (\d+) > (\S+);", cmd)
                    if m:                                     # serial file receive: echo off, read N raw bytes
                        need, dst, got = int(m.group(1)), m.group(2), d[i:]
                        while len(got) < need:
                            more = c.recv(4096)
                            if not more:
                                return
                            got += more
                        files[dst], pend, d, i = got[:need], got[need:], b"", 0
                        c.sendall(b"RX_DONE\r\n# ")
                        break
                    out = run_line(cmd)
                    c.sendall((out + "\r\n" if out else "").encode() + b"# ")
                elif ch == b"\x03":
                    conn["edge_stop"] = True
                    line = b""; c.sendall(b"^C\r\n# ")
                elif ch == b"\x7f":
                    if line:
                        line = line[:-1]; c.sendall(b"\b \b")
                else:
                    line += ch; c.sendall(ch)

    threading.Thread(target=udp, daemon=True).start()
    t = socket.socket(); t.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); t.bind(("127.0.0.1", a.tty_port)); t.listen(1)
    print(f"mock board: UDP 127.0.0.1:{a.udp}, console tcp 127.0.0.1:{a.tty_port}", flush=True)
    while True:
        c, _ = t.accept()
        threading.Thread(target=monitor if a.start == "rvmon" else shell, args=(c,), daemon=True).start()


if __name__ == "__main__":
    sys.exit(main())
