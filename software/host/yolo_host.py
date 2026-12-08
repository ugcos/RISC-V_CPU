"""V5 PC host tool for the npu_v5_uart_top bitstream (H-A / H-B).

Needs Python 3.10 + numpy + pyserial only (no other project files at run time).
Never downloads or flashes the FPGA; it only talks to the UART.

  python yolo_host.py --port COM5 ping
  python yolo_host.py --port COM5 info
  python yolo_host.py --port COM5 memtest --mbytes 1          # 1 MiB random write/read + CRC inject
  python yolo_host.py --port COM5 bench                       # DDR bandwidth table
  python yolo_host.py --port COM5 load FILE --addr 0x01000000 # upload a blob (e.g. weights)
  python yolo_host.py --port COM5 dump --addr A --len N --out F
  python yolo_host.py --port COM5 baud 1000000                # switch both sides, then ping
  python yolo_host.py --port COM5 hb [--data hb_layers]       # full-size 1x1 layers vs golden
  python yolo_host.py --port COM5 netload | netvec --sets fixed16 --limit 1 | locate | stopread --stop L | demo
  python yolo_host.py --port COM5 demo --image my.jpg | --dir photos\    (any photo; float boxes need torch CPU)
  python yolo_host.py --port COM5 netload --pack net_pack_320 ; demo --pack net_pack_320      (320x320 input)
hb data (per layer: uploads, golden, geometry) is produced by make_board_pack_hb.py.
Results: --out DIR (default ./results next to this script in a board pack,
otherwise npu_accel_v5/reports/board_ha).
Cycle numbers are RTL counters; MB/s use the configured 93.75 MHz (RTL计数/配置频率93.75MHz).
"""
import argparse, json, os, random, struct, sys, time, zlib
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import v5proto as P

F_CLK = 93.75e6
DEFAULT_BAUD = 921600
DEFAULT_PACK = (HERE / "net_pack") if (HERE / "net_pack").is_dir() else (HERE.parent / "reports" / "net_pack")
DEFAULT_DEMO = (HERE / "demo") if (HERE / "demo").is_dir() else (HERE.parent / "reports" / "hd_demo")
OUT = (HERE / "results") if ((HERE / "hb_layers").is_dir() or (HERE / "net_pack").is_dir()) else (HERE.parent / "reports" / "board_ha")


class UdpPort:
    """Serial-like adapter for the A-version (Ethernet) bitstream: one v5proto request per UDP datagram,
    one response datagram back. port = 'udp:IP:PORT' (the PC needs a static ARP entry for IP)."""
    def __init__(self, spec, timeout, local_port=5006, drop=0.0):
        import socket, random
        _, ip, port = spec.split(":")
        self.addr = (ip, int(port))
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.bind(("", local_port))           # fixed source port (firewall rule by port); 0 = random
        self.buf = bytearray()
        self.timeout = timeout
        self.baudrate = 0
        self.drop, self.rng = drop, random.Random(20261024)   # test only: drop this fraction of datagrams
        self.dropped = 0

    def write(self, pkt):
        if self.drop and self.rng.random() < self.drop:
            self.dropped += 1; return
        self.sock.sendto(pkt, self.addr)

    def read(self, n):
        import socket
        while len(self.buf) < n:
            self.sock.settimeout(self.timeout)
            try:
                d, src = self.sock.recvfrom(2048)
            except socket.timeout:
                break
            if self.drop and self.rng.random() < self.drop:
                self.dropped += 1; continue
            if src[0] == self.addr[0]:
                self.buf += d
        out = bytes(self.buf[:n]); del self.buf[:n]
        return out

    def recv_one(self, timeout):
        """Next datagram from the board, or None after timeout (windowed transfers parse per datagram)."""
        import socket
        self.sock.settimeout(timeout)
        while True:
            try:
                d, src = self.sock.recvfrom(2048)
            except socket.timeout:
                return None
            if self.drop and self.rng.random() < self.drop:
                self.dropped += 1; continue
            if src[0] == self.addr[0]:
                return d

    def reset_input_buffer(self):
        import socket
        self.buf.clear()
        self.sock.settimeout(0.0)
        try:
            while True:
                self.sock.recvfrom(2048)
        except (BlockingIOError, socket.timeout, OSError):
            pass


class RawUdpPort(UdpPort):
    """'udpraw:IP:PORT': same datagrams as UdpPort, but each request is sent as a complete Ethernet frame
    through Npcap with IPv4/UDP checksums computed here. Such frames carry no checksum-offload request, so
    the NIC does not insert checksums (I219-V/e1dn sometimes inserts at offset 0, overwriting dst MAC[0:2]).
    Replies are still received on the bound UDP socket. From the Ethernet handover v2 (yolo_host_raw.py);
    the Ethernet/IP/UDP header is a template built once, only length, IP id and the checksums change."""
    def __init__(self, spec, timeout, local_port=5006, drop=0.0, dev=None, src_mac=None, dst_mac=None, src_ip=None):
        import ctypes
        super().__init__(spec, timeout, local_port, drop)
        self.src_port = self.sock.getsockname()[1]
        self.src_ip, self.dst_ip = bytes(map(int, src_ip.split("."))), bytes(map(int, self.addr[0].split(".")))
        self.src_mac, self.dst_mac = bytes.fromhex(src_mac.replace("-", "").replace(":", "")), \
            bytes.fromhex(dst_mac.replace("-", "").replace(":", ""))
        self.ip_id = random.SystemRandom().randrange(1 << 16)
        self.eth_hdr = self.dst_mac + self.src_mac + b"\x08\x00"
        self.ports = struct.pack("!HH", self.src_port, self.addr[1])
        self.ip_sum0 = self._sum(struct.pack("!BBHHHBBH4s4s", 0x45, 0, 0, 0, 0, 128, 17, 0, self.src_ip, self.dst_ip))
        self.ph_sum0 = self._sum(self.src_ip + self.dst_ip + struct.pack("!BB", 0, 17) + self.ports)
        os.add_dll_directory(r"C:\Windows\System32\Npcap")
        self.lib = lib = ctypes.CDLL(r"C:\Windows\System32\Npcap\wpcap.dll")
        lib.pcap_open_live.argtypes = [ctypes.c_char_p, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_char_p]
        lib.pcap_open_live.restype = ctypes.c_void_p
        lib.pcap_sendpacket.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_ubyte), ctypes.c_int]
        lib.pcap_sendpacket.restype = ctypes.c_int
        err = ctypes.create_string_buffer(256)
        self.handle = lib.pcap_open_live(dev.encode(), 65536, 0, 100, err)
        if not self.handle:
            raise OSError(f"pcap_open_live({dev}): {err.value.decode(errors='replace')}")

    @staticmethod
    def _sum(b):
        """Ones'-complement sum (not yet inverted) of 16-bit big-endian words."""
        if len(b) % 2:
            b += b"\0"
        s = sum(struct.unpack(f"!{len(b) // 2}H", b))
        while s >> 16:
            s = (s & 0xFFFF) + (s >> 16)
        return s

    @staticmethod
    def _fold(s):
        while s >> 16:
            s = (s & 0xFFFF) + (s >> 16)
        return ~s & 0xFFFF

    def frame(self, pkt, ip_id):
        ulen = 8 + len(pkt)
        uck = self._fold(self.ph_sum0 + ulen + ulen + self._sum(pkt)) or 0xFFFF     # pseudo-header length + UDP length
        udp = self.ports + struct.pack("!HH", ulen, uck) + pkt
        ick = self._fold(self.ip_sum0 + 20 + ulen + ip_id)
        ip = struct.pack("!BBHHHBBH", 0x45, 0, 20 + ulen, ip_id, 0, 128, 17, ick) + self.src_ip + self.dst_ip
        f = self.eth_hdr + ip + udp
        return f + b"\0" * max(0, 60 - len(f))

    def write(self, pkt):
        import ctypes
        if self.drop and self.rng.random() < self.drop:
            self.dropped += 1; return
        f = self.frame(pkt, self.ip_id); self.ip_id = (self.ip_id + 1) & 0xFFFF
        if self.lib.pcap_sendpacket(self.handle, (ctypes.c_ubyte * len(f)).from_buffer_copy(f), len(f)) != 0:
            raise OSError("pcap_sendpacket failed")


RX_FIFO_BYTES = 8192            # board RX FIFO (v5_eth_front rxq, AW=13): at most 5 full 1456-byte WRITE requests


class Link:
    def __init__(self, port, baud, timeout=1.0, retries=4, udp_local=5006, udp_drop=0.0, raw=None, window=1):
        if str(port).startswith("udpraw:"):
            self.ser = RawUdpPort(port, timeout, udp_local, udp_drop, **(raw or {}))
            self.chunk = 1440
        elif str(port).startswith("udp:"):
            self.ser = UdpPort(port, timeout, udp_local, udp_drop)
            self.chunk = 1440                      # UDP payload <= 1472 B: request header + 1440 data bytes
        else:
            try:
                import serial
            except ImportError:
                sys.exit("pyserial is not installed in this interpreter (ask before installing)")
            self.ser = serial.Serial(port, baud, timeout=timeout)
            self.chunk = P.BUF_BYTES
        self.retries, self.tag = retries, 0
        self.stats = {"requests": 0, "retries": 0, "nak_crc": 0, "timeouts": 0, "bad_resp_crc": 0,
                      "out_of_order": 0, "stale": 0, "gap_resend": 0}
        # windowed WRITE/READ (UDP only): W requests in flight; W * 1456 B must fit the board RX FIFO
        self.window = window if hasattr(self.ser, "recv_one") else 1
        if self.window * (self.chunk + 16) > RX_FIFO_BYTES:
            raise ValueError(f"window {window} x {self.chunk + 16} B exceeds the board RX FIFO ({RX_FIFO_BYTES} B)")
        self.win_timeout = min(timeout, 0.3)
        self.events = []               # windowed path: (time, kind, detail) for every timeout / gap / stale reply
        self.ser.reset_input_buffer()

    def _read_exact(self, n):
        b = self.ser.read(n)
        if len(b) != n:
            raise TimeoutError
        return b

    def xfer(self, cmd, addr=0, length=0, payload=b"", corrupt=False, expect_status=0):
        """Send one request, retry on timeout / NAK-crc / bad response CRC."""
        for attempt in range(self.retries + 1):
            self.tag = (self.tag + 1) & 0xFF
            pkt = P.request(cmd, self.tag, addr, length, payload, corrupt=corrupt and attempt == 0)
            self.ser.write(pkt)
            self.stats["requests"] += 1
            try:
                r = P.read_response(self._read_exact)
            except TimeoutError:
                self.stats["timeouts"] += 1; self.stats["retries"] += 1
                time.sleep(0.25); self.ser.reset_input_buffer()
                continue
            if not r.crc_ok or r.tag != self.tag:
                self.stats["bad_resp_crc"] += 1; self.stats["retries"] += 1
                time.sleep(0.25); self.ser.reset_input_buffer()
                continue
            if r.status == 1:
                self.stats["nak_crc"] += 1
                if corrupt and attempt == 0:
                    continue          # injected error: retransmit the correct packet
                self.stats["retries"] += 1
                continue
            if r.status != expect_status:
                raise RuntimeError(f"cmd {cmd:#x} addr {addr:#x}: {P.STATUS.get(r.status, r.status)}")
            return r
        raise RuntimeError(f"cmd {cmd:#x} addr {addr:#x}: no valid response after retries")

    def reg_rd(self, reg): return self.xfer(P.REGRD, reg).value
    def reg_wr(self, reg, v): self.xfer(P.REGWR, reg, 4, struct.pack("<I", v & 0xFFFFFFFF))

    def _event(self, kind, detail):
        self.stats[kind] += 1
        if len(self.events) < 1000:
            self.events.append((round(time.time(), 4), kind, detail))

    def xfer_window(self, reqs):
        """reqs: [(cmd, addr, length, payload)], idempotent WRITE/READ only. Up to self.window requests in
        flight; replies matched by tag. The board answers strictly in order, so a reply for a later tag means
        the older in-flight requests were lost (e.g. dropped at a full RX FIFO): those are resent at once.
        A timeout resends everything in flight. Every such event is counted and logged in self.events."""
        from collections import deque
        res, tries = [None] * len(reqs), [0] * len(reqs)
        inflight, order, nxt = {}, deque(), 0

        def send(i):
            self.tag = (self.tag + 1) & 0xFF
            while self.tag in inflight:
                self.tag = (self.tag + 1) & 0xFF
            c, a, n, pay = reqs[i]
            self.ser.write(P.request(c, self.tag, a, n, pay))
            self.stats["requests"] += 1
            inflight[self.tag] = i; order.append(self.tag)

        def resend(i, kind):
            tries[i] += 1; self.stats["retries"] += 1
            if tries[i] > self.retries:
                c, a, _, _ = reqs[i]
                raise RuntimeError(f"cmd {c:#x} addr {a:#x}: no valid response after retries ({kind})")
            send(i)

        while nxt < len(reqs) or inflight:
            while nxt < len(reqs) and len(inflight) < self.window:
                send(nxt); nxt += 1
            d = self.ser.recv_one(self.win_timeout)
            if d is None:
                redo = [inflight[t] for t in order]
                self._event("timeouts", [reqs[i][1] for i in redo])
                inflight.clear(); order.clear()
                for i in redo:
                    resend(i, "timeout")
                continue
            try:
                r = P.parse_stream(d)[0]
            except (ValueError, struct.error, IndexError):
                self._event("bad_resp_crc", len(d)); continue
            if not r.crc_ok:
                self._event("bad_resp_crc", len(d)); continue
            if r.tag not in inflight:
                self._event("stale", r.tag); continue          # late reply to a request already resent
            if r.tag != order[0]:
                lost = []
                while order[0] != r.tag:
                    lost.append(inflight.pop(order.popleft()))
                self._event("out_of_order", r.tag)
                for i in lost:
                    self.stats["gap_resend"] += 1; resend(i, "gap")
            order.remove(r.tag); i = inflight.pop(r.tag)
            if r.status == 1:
                self.stats["nak_crc"] += 1; resend(i, "nak"); continue
            if r.status != 0:
                raise RuntimeError(f"cmd {reqs[i][0]:#x} addr {reqs[i][1]:#x}: {P.STATUS.get(r.status, r.status)}")
            res[i] = r
        return res

    def write(self, addr, data, corrupt_first=False):
        if self.window > 1 and not corrupt_first:
            self.xfer_window([(P.WRITE, addr + off, min(self.chunk, len(data) - off), data[off:off + self.chunk])
                              for off in range(0, len(data), self.chunk)])
            return
        for off in range(0, len(data), self.chunk):
            self.xfer(P.WRITE, addr + off, min(self.chunk, len(data) - off),
                      data[off:off + self.chunk], corrupt=corrupt_first and off == 0)

    def read(self, addr, n):
        if self.window > 1:
            reqs = [(P.READ, addr + off, min(self.chunk, n - off), b"") for off in range(0, n, self.chunk)]
            rs = self.xfer_window(reqs)
            if any(len(r.payload) != q[2] for r, q in zip(rs, reqs)):
                raise RuntimeError("short read")
            return b"".join(r.payload for r in rs)
        out = bytearray()
        for off in range(0, n, self.chunk):
            m = min(self.chunk, n - off)
            r = self.xfer(P.READ, addr + off, m)
            if len(r.payload) != m:
                raise RuntimeError("short read")
            out += r.payload
        return bytes(out)

    def ddr_crc(self, addr, n):
        old = self.ser.timeout
        self.ser.timeout = max(old, n / 2e6 + 1.0)   # 32 cycles per line in RTL
        try:
            return self.xfer(P.DDRCRC, addr, n).value
        finally:
            self.ser.timeout = old


def save(name, obj):
    OUT.mkdir(parents=True, exist_ok=True)
    p = OUT / (time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()) + "_" + name + ".json")
    p.write_text(json.dumps(obj, indent=2, ensure_ascii=False), encoding="utf-8")
    print("saved", p)


def cmd_info(L, a):
    regs = {"id": P.R_ID, "build": P.R_BUILD, "status": P.R_STATUS, "baud_div": P.R_BAUD,
            "dma_cfg": P.R_DMA_CFG, "link_ok_crc": P.R_LINK0, "link_drop_ferr": P.R_LINK1, "link_tmo": P.R_LINK2}
    v = {k: L.reg_rd(r) for k, r in regs.items()}
    v["cycles"] = L.reg_rd(P.R_CYC_LO) | (L.reg_rd(P.R_CYC_HI) << 32)
    for k, x in v.items():
        print(f"{k:16s} {x:#010x}")
    return v


def cmd_memtest(L, a):
    rng = random.Random(a.seed)
    n = int(a.mbytes * (1 << 20))
    data = bytes(rng.getrandbits(8) for _ in range(n))
    res = {"bytes": n, "addr": a.addr, "seed": a.seed, "baud": a.baud}
    t0 = time.time(); L.write(a.addr, data, corrupt_first=True); t1 = time.time()
    res["write_s"] = t1 - t0; res["write_KBps"] = n / 1024 / (t1 - t0)
    crc = L.ddr_crc(a.addr, (n // 32) * 32)
    res["ddr_crc_match"] = crc == (zlib.crc32(data[:(n // 32) * 32]) & 0xFFFFFFFF)
    t2 = time.time(); back = L.read(a.addr, n); t3 = time.time()
    res["read_s"] = t3 - t2; res["read_KBps"] = n / 1024 / (t3 - t2)
    bad = [i for i in range(n) if back[i] != data[i]]
    res["mismatch_bytes"] = len(bad); res["first_mismatch"] = bad[:8]
    for i in bad[:16]:
        print(f"MISMATCH memtest addr {a.addr + i:#010x} (offset {i}): got {back[i]:#04x} expected {data[i]:#04x}")
    res["crc_injection_nak_seen"] = L.stats["nak_crc"] >= 1
    res["link_stats"] = dict(L.stats)
    res["weights_0p9MB_load_s_est"] = 0.9e6 / (n / (t1 - t0))
    res["pass"] = res["mismatch_bytes"] == 0 and res["ddr_crc_match"] and res["crc_injection_nak_seen"]
    print(json.dumps(res, indent=1)); save("memtest", res)
    return res


BENCH = [  # name, mode, chunk_lines, stride_bytes, count
    ("seq_wr_4K", 0, 128, 0, 1), ("seq_rd_4K", 1, 128, 0, 1),
    ("seq_wr_64K", 0, 2048, 0, 1), ("seq_rd_64K", 1, 2048, 0, 1),
    ("seq_wr_1M", 0, 32768, 0, 1), ("seq_rd_1M", 1, 32768, 0, 1),
    ("str64_wr", 2, 2, 512, 4096), ("str64_rd", 3, 2, 512, 4096),
    ("str256_wr", 2, 8, 2048, 1024), ("str256_rd", 3, 8, 2048, 1024),
    ("mixed_1M", 4, 32768, 0, 1),
]


def cmd_bench(L, a):
    rows = []
    for out in a.outstanding:
        for burst in a.bursts:
            L.reg_wr(P.R_DMA_CFG, (out << 16) | burst)
            for name, mode, chunk, stride, count in BENCH:
                base_a = 0x01000000 if mode in (0, 1, 4) else 0x03000000
                L.reg_wr(P.R_B_MODE, mode); L.reg_wr(P.R_B_BASE_A, base_a); L.reg_wr(P.R_B_BASE_B, 0x05000000)
                L.reg_wr(P.R_B_CHUNK, chunk); L.reg_wr(P.R_B_STRIDE, stride); L.reg_wr(P.R_B_COUNT, count)
                L.reg_wr(P.R_B_SEED, 0x5EED0000 + chunk)
                L.reg_wr(P.R_CLEAR, 1)
                L.reg_wr(P.R_B_START, 1)
                t0 = time.time()
                while L.reg_rd(P.R_B_STATUS) & 1:
                    if time.time() - t0 > 10: raise RuntimeError("bench hang")
                cyc, err = L.reg_rd(P.R_B_CYCLES), L.reg_rd(P.R_B_ERR)
                rd, wr = L.reg_rd(P.R_B_RD), L.reg_rd(P.R_B_WR)
                lat = L.reg_rd(P.R_RLAT)
                byts = (rd + wr) * 32
                mbps = byts / (cyc / F_CLK) / 1e6 if cyc else 0
                row = {"test": name, "outstanding": out, "burst": burst, "cycles": cyc, "bytes": byts,
                       "MBps": round(mbps, 1), "B_per_cycle": round(byts / cyc, 2) if cyc else 0,
                       "err_lines": err, "rlat_min": lat & 0xFFFF, "rlat_max": lat >> 16,
                       "pct_of_4266MBps": round(100 * mbps / 4264.0, 1)}
                rows.append(row)
                print(f"{name:11s} out={out} burst={burst:3d} cyc={cyc:9d} {mbps:8.1f} MB/s "
                      f"{row['B_per_cycle']:6.2f} B/cyc err={err} rlat={row['rlat_min']}..{row['rlat_max']}")
    res = {"rows": rows, "note": "RTL计数/配置频率93.75MHz; theory 1066 Mbps x 32 bit = 4264 MB/s",
           "pass": all(r["err_lines"] == 0 for r in rows)}
    save("bench", res)
    return res


def cmd_load(L, a):
    data = Path(a.file).read_bytes()
    t0 = time.time(); L.write(a.addr, data); dt = time.time() - t0
    ok = L.ddr_crc(a.addr, (len(data) // 32) * 32) == (zlib.crc32(data[:(len(data) // 32) * 32]) & 0xFFFFFFFF)
    res = {"file": a.file, "bytes": len(data), "addr": a.addr, "seconds": dt, "crc_ok": ok, "link": L.stats}
    print(json.dumps(res, indent=1)); save("load", res)


def cmd_dump(L, a):
    Path(a.out).write_bytes(L.read(a.addr, a.len)); print("wrote", a.out)


R_NPU_CTRL, R_NPU_DESC, R_NPU_FIRST, R_NPU_STOP, R_NPU_STATUS, R_NPU_LAYER, R_NPU_CYC = \
    0x100, 0x104, 0x108, 0x10C, 0x110, 0x114, 0x118
PERF_KEYS = ["total", "param", "lut", "sched", "aload", "store", "rd_bytes", "wr_bytes"]


def npu_run(L, first, stop, timeout=120, perf=True):
    L.reg_wr(R_NPU_DESC, 0x00100000); L.reg_wr(R_NPU_FIRST, first); L.reg_wr(R_NPU_STOP, stop)
    L.reg_wr(R_NPU_CTRL, 1)
    t0 = time.time()
    while True:
        st = L.reg_rd(R_NPU_STATUS)
        if st & 2: break
        if time.time() - t0 > timeout:
            raise RuntimeError(f"NPU timeout after {timeout} s: current layer {L.reg_rd(R_NPU_LAYER)}, "
                               f"status {st:#x}, run cycles {L.reg_rd(R_NPU_CYC)}")
    err = (st >> 8) & 0xFF
    perf = [{k: L.reg_rd(0x1000 + ((j * 8 + w) * 4)) for w, k in enumerate(PERF_KEYS)}
            for j in range(first, stop + 1)] if perf else []      # 8 REGRD per layer: 1112 round trips for 139
    return err, L.reg_rd(R_NPU_CYC), perf


def run_chain_case(L, a, cdir, meta):
    """Prefill 0xEE envelopes, upload, run layers first..stop, compare every produced tensor."""
    import numpy as np
    r = {"layer": meta["layer"], "name": meta["name"], "first": meta["first"], "stop": meta["stop"]}
    try:
        t0 = time.time()
        for f in meta["prefill"]:
            L.write(f["addr"], bytes([0xEE]) * f["bytes"])
        for u in meta["uploads"]:
            b = (cdir / u["file"]).read_bytes()
            L.write(u["addr"], b if len(b) % 32 == 0 else b + bytes(32 - len(b) % 32))
        r["upload_s"] = round(time.time() - t0, 1)
        err, cyc, perf = npu_run(L, meta["first"], meta["stop"], timeout=a.timeout)
        r.update({"err": err, "cycles": cyc, "perf": perf})
        mism = 0; r["tensors"] = {}
        for c in meta["checks"]:
            got = read_view(L, c)
            exp = np.fromfile(cdir / c["golden"], np.int8).reshape(-1, c["C"])
            m = compare(f"{meta['name']} {c['name']}", got, exp, c["W"])
            r["tensors"][c["name"]] = m; mism += m
        r["mismatch_bytes"] = mism
        r["pass"] = err == 0 and mism == 0
        if err:
            print(f"NPU ERROR {meta['name']}: error code {err:#04x} at layer {L.reg_rd(R_NPU_LAYER)}")
    except Exception as e:
        r["pass"] = False; r["exception"] = f"{type(e).__name__}: {e}"
        print(f"FAIL {meta['name']}: {r['exception']}")
    return r


def cmd_hb(L, a):
    """Full-size 1x1/pred layers on the board vs the SW golden (one layer per run).
    Every layer is reported: PASS, or FAIL with the first mismatching bytes
    (pixel, y/x, channel, DDR address, got, expected), or a timeout/link error."""
    import numpy as np
    data = Path(a.data)
    if not (data / "index.json").is_file():
        raise SystemExit(f"hb data not found in {data} (run make_board_pack_hb.py)")
    index = json.loads((data / "index.json").read_text(encoding="utf-8"))
    rows = []
    for case in index["cases"]:
        if a.layers and case["layer"] not in a.layers:
            continue
        cdir = data / case["dir"]
        meta = json.loads((cdir / "case.json").read_text(encoding="utf-8"))
        i, name = meta["layer"], meta["name"]
        if "uploads_first" in meta:                  # e.g. run another layer first in the same session
            pre = json.loads((data / meta["uploads_first"] / "case.json").read_text(encoding="utf-8"))
            for u in pre["uploads"]:
                b = (data / meta["uploads_first"] / u["file"]).read_bytes()
                L.write(u["addr"], b if len(b) % 32 == 0 else b + bytes(32 - len(b) % 32))
            e0, c0, _ = npu_run(L, 0, 0, timeout=a.timeout)
            print(f"  (ran {pre['name']} first in this session: err={e0} cycles={c0})")
        if "checks" in meta:                         # multi-layer chain case (H-C pack)
            r = run_chain_case(L, a, cdir, meta)
            rows.append(r)
            print(f"{meta['name']:48s} {'PASS' if r['pass'] else 'FAIL'} layers {meta['first']}..{meta['stop']} "
                  f"cyc={r.get('cycles')} mismatch={r.get('mismatch_bytes')}", flush=True)
            continue
        r = {"layer": i, "name": name, "M": meta["M"], "N": meta["C"], "K": meta["K"], "model_B": meta["model_B"]}
        try:
            g = np.fromfile(cdir / meta["golden"], np.int8).reshape(meta["M"], meta["C"])
            base, stride, C, M = meta["out_base"], meta["out_stride"], meta["C"], meta["M"]
            span = M * stride
            obase = base - base % 32
            fill = bytes([0xEE]) * (((span + base % 32) + 31) // 32 * 32)
            t0 = time.time()
            L.write(obase, fill)                                    # 0xEE envelope around the output
            for u in meta["uploads"]:
                b = (cdir / u["file"]).read_bytes()
                L.write(u["addr"], b if len(b) % 32 == 0 else b + bytes(32 - len(b) % 32))
            r["upload_s"] = round(time.time() - t0, 1)
            err, cyc, perf = npu_run(L, 0, 0, timeout=a.timeout)
            r.update({"err": err, "cycles": cyc, "perf": perf[0]})
            back = np.frombuffer(L.read(obase, len(fill)), np.uint8)[base % 32:][:span].reshape(M, stride)
            got = back[:, :C].astype(np.int8)
            diff = np.argwhere(got != g)
            other = (back[:, C:] != 0xEE) if stride > C else np.zeros((M, 0), bool)
            r["mismatch_bytes"] = int(len(diff)); r["outside_slice_written"] = int(other.sum())
            r["bit_exact"] = len(diff) == 0
            r["first_mismatch"] = []
            for (pix, c) in diff[:16]:
                y, x = divmod(int(pix), meta["W"])
                rec = {"pixel": int(pix), "y": y, "x": x, "channel": int(c),
                       "ddr_addr": base + int(pix) * stride + int(c), "got": int(got[pix, c]), "expected": int(g[pix, c])}
                r["first_mismatch"].append(rec)
                print(f"MISMATCH L{i} {name}: pixel {pix} (y={y},x={x}) ch {c} addr {rec['ddr_addr']:#010x} "
                      f"got {rec['got']} expected {rec['expected']}")
            if r["outside_slice_written"]:
                pix, c = np.argwhere(other)[0]
                print(f"MISMATCH L{i} {name}: byte outside the channel slice written at pixel {pix} offset {C + int(c)}")
            r["pass"] = err == 0 and r["bit_exact"] and r["outside_slice_written"] == 0
            if "expect_mismatch" in meta:
                # diagnostic case with a predicted outcome (e.g. a known H-B defect)
                r["expect_mismatch"] = meta["expect_mismatch"]
                r["as_expected"] = err == 0 and r["mismatch_bytes"] == meta["expect_mismatch"]
                print(f"EXPECTED L{i} {name}: predicted mismatch {meta['expect_mismatch']} bytes "
                      f"({meta.get('expect_note', '')}), measured {r['mismatch_bytes']} -> "
                      f"{'AS EXPECTED' if r['as_expected'] else 'NOT AS EXPECTED'}")
            if err:
                print(f"NPU ERROR L{i} {name}: error code {err:#04x}")
        except Exception as e:                                       # never swallowed: reported per layer
            r["pass"] = False
            r["exception"] = f"{type(e).__name__}: {e}"
            print(f"FAIL L{i} {name}: {r['exception']}")
        rows.append(r)
        print(f"L{i:3d} {name:40s} {'PASS' if r['pass'] else 'FAIL'} cyc={r.get('cycles')} modelB={r['model_B']} "
              f"mismatch={r.get('mismatch_bytes')}", flush=True)
    ok = lambda x: x.get("as_expected", x["pass"])
    res = {"img": index["img"], "rows": rows, "pass": bool(rows) and all(ok(x) for x in rows),
           "note": "cycles: RTL counters / configured 93.75 MHz; upload via UART not counted"}
    save("hb", res)
    print("HB", "PASS" if res["pass"] else "FAIL")
    return res


# ---------------- H-D: whole network ----------------
def load_net(a):
    pack = Path(a.pack)
    if not (pack / "net.json").is_file():
        raise SystemExit(f"net pack not found in {pack} (run make_net_pack.py)")
    return pack, json.loads((pack / "net.json").read_text(encoding="utf-8"))


def cmd_netload(L, a):
    """Upload the 139 descriptors and all parameters (once per power-on); verify with DDRCRC."""
    pack, net = load_net(a)
    t0 = time.time(); n = 0
    for u in net["uploads"]:
        b = (pack / u["file"]).read_bytes()
        b = b if len(b) % 32 == 0 else b + bytes(32 - len(b) % 32)
        L.write(u["addr"], b); n += len(b)
        if L.ddr_crc(u["addr"], len(b)) != (zlib.crc32(b) & 0xFFFFFFFF):
            raise RuntimeError(f"DDRCRC mismatch after upload {u['file']} @ {u['addr']:#x}")
    res = {"bytes": n, "seconds": round(time.time() - t0, 1), "pass": True}
    print(f"netload: {n} bytes in {res['seconds']} s, DDRCRC verified"); save("netload", res)
    return res


def run_frame(L, net, inp, stop=None, timeout=60, perf=True):
    """Upload one input (int8 HWC), run layers 0..stop, return (err, cycles, perf list)."""
    v = net["views"][net["input"]]
    L.write(v["base"], inp.tobytes())
    stop = net["last_layer"] if stop is None else stop
    return npu_run(L, 0, stop, timeout=timeout, perf=perf)


def read_view(L, v):
    """Read a tensor view (base, pixel stride, C) back as int8 [H*W][C]."""
    import numpy as np
    n = v["H"] * v["W"]
    base, stride = v["base"], v["stride"]
    lo = base - base % 32
    raw = np.frombuffer(L.read(lo, ((base % 32) + n * stride + 31) // 32 * 32), np.uint8)
    return raw[base % 32:][:n * stride].reshape(n, stride)[:, :v["C"]].astype(np.int8)


def golden(f, v):
    """Golden tensor file -> int8 [H*W][C] (older packs zero-pad the last word: keep H*W*C bytes)."""
    import numpy as np
    n = v["H"] * v["W"] * v["C"]
    g = np.fromfile(f, np.int8)
    if g.size < n:
        raise RuntimeError(f"golden {f.name}: {g.size} bytes < {n}")
    return g[:n].reshape(-1, v["C"])


def compare(name, got, exp, W):
    import numpy as np
    diff = np.argwhere(got != exp)
    for (pix, c) in diff[:8]:
        y, x = divmod(int(pix), W)
        print(f"MISMATCH {name}: pixel {pix} (y={y},x={x}) ch {c} got {int(got[pix, c])} expected {int(exp[pix, c])}")
    return int(len(diff))


def cmd_netvec(L, a):
    """SW vector images: input_q -> whole network -> 9 heads compared byte for byte with the golden."""
    import numpy as np
    pack, net = load_net(a)
    tags = []
    for sname in a.sets.split(","):
        tags += [(sname, t) for t in net["sets"][sname]]
    if a.limit:
        tags = tags[:a.limit]
    rows = []
    for sname, tag in tags:
        d = pack / "vectors" / tag
        r = {"set": sname, "image": tag}
        try:
            inp = np.fromfile(d / "input_q.bin", np.int8)
            err, cyc, perf = run_frame(L, net, inp, timeout=a.timeout)
            r.update({"err": err, "cycles": cyc})
            mism = 0
            heads = {}
            for h in net["heads"]:
                v = net["views"][h]
                got = read_view(L, v); heads[h] = got
                exp = golden(d / f"{h}.bin", v)
                mism += compare(f"{tag} {h}", got, exp, v["W"])
            r["mismatch_bytes"] = mism
            r["pass"] = err == 0 and mism == 0
            if a.perf:
                r["perf"] = perf
            if err:
                print(f"NPU ERROR image {tag}: error code {err:#04x} at layer {L.reg_rd(R_NPU_LAYER)}")
        except Exception as e:
            r["pass"] = False; r["exception"] = f"{type(e).__name__}: {e}"
            print(f"FAIL image {tag}: {r['exception']}")
        rows.append(r)
        print(f"{sname:9s} {tag} {'PASS' if r['pass'] else 'FAIL'} cycles={r.get('cycles')} "
              f"({r.get('cycles', 0) / 93.75e6 * 1e3:.1f} ms @93.75MHz) mismatch={r.get('mismatch_bytes')}", flush=True)
    cyc = [x["cycles"] for x in rows if x.get("cycles")]
    loc = None
    if any(not x["pass"] for x in rows) and not a.no_locate:
        bad = next(x["image"] for x in rows if not x["pass"])
        print(f"netvec: image {bad} failed -> locating the first differing layer with stopread bisection on {a.vec}")
        try:
            loc = locate_first_bad(L, net, pack, a.vec, a.timeout)
        except Exception as e:
            loc = {"exception": f"{type(e).__name__}: {e}"}; print("LOCATE failed:", loc["exception"])
    res = {"rows": rows, "locate": loc, "pass": bool(rows) and all(x["pass"] for x in rows),
           "frame_cycles_mean": (sum(cyc) / len(cyc)) if cyc else None,
           "fps_at_93p75MHz": (93.75e6 / (sum(cyc) / len(cyc))) if cyc else None,
           "note": "RTL计数/配置频率93.75MHz; UART upload/readback not counted"}
    save("netvec", res)
    print("NETVEC", "PASS" if res["pass"] else "FAIL", f"mean {res['frame_cycles_mean']} cycles")
    return res


def layer_ok(L, net, d, k):
    """After running layers 0..k: does layer k's output equal the golden?  -> (ok, got, exp)."""
    import numpy as np
    v = net["views"][net["layers"][k]["output"]]
    exp = golden(d / f"{net['layers'][k]['output']}.bin", v)
    n = v["H"] * v["W"] * v["C"]
    if v["stride"] == v["C"] and v["base"] % 32 == 0 and n % 32 == 0:     # contiguous: on-board CRC, no readback
        if L.ddr_crc(v["base"], n) == (zlib.crc32(exp.tobytes()) & 0xFFFFFFFF):
            return True, None, exp
    got = read_view(L, v)
    return bool(np.array_equal(got, exp)), got, exp


def locate_first_bad(L, net, pack, tag, timeout=60):
    """Bisect stop = 1..last on a full-dump image: smallest k whose output differs after running 0..k.
    Assumes a difference persists downstream (true for a wrong value feeding later layers)."""
    import numpy as np
    d = pack / "vectors" / tag
    last = net["last_layer"]
    if not (d / f"{net['layers'][1]['output']}.bin").exists():
        print(f"LOCATE: {tag} has no intermediate tensors in this pack (need a full-dump image)"); return None
    L.write(net["views"][net["input"]]["base"], np.fromfile(d / "input_q.bin", np.int8).tobytes())   # input stays in DDR
    t0, steps = time.time(), []

    def probe(k):
        err, cyc, _ = npu_run(L, 0, k, timeout=timeout)
        ok, got, exp = layer_ok(L, net, d, k)
        ok = ok and err == 0
        steps.append({"stop": k, "ok": ok, "err": err}); print(f"  stop={k:3d} {'same' if ok else 'DIFF'}", flush=True)
        return ok, got, exp, err

    if probe(last)[0]:
        res = {"image": tag, "first_bad_layer": None, "steps": steps, "seconds": round(time.time() - t0, 1)}
        print(f"LOCATE: {tag} matches the golden at every probed layer (failure depends on the input image)")
        return res
    lo, hi = 1, last
    while lo < hi:
        mid = (lo + hi) // 2
        if probe(mid)[0]:
            lo = mid + 1
        else:
            hi = mid
    ok, got, exp, err = probe(lo)
    lay = net["layers"][lo]; v = net["views"][lay["output"]]
    if got is None:
        got = read_view(L, v)
    diff = np.argwhere(got != exp)
    res = {"image": tag, "first_bad_layer": lo, "name": lay["name"], "type": lay["type"], "err": err,
           "mismatch_bytes": int(len(diff)), "steps": steps, "seconds": round(time.time() - t0, 1)}
    if len(diff):
        pix, c = map(int, diff[0]); y, x = divmod(pix, v["W"])
        res.update(first_pixel=pix, y=y, x=x, channel=c, got=int(got[pix, c]), expected=int(exp[pix, c]),
                   addr=v["base"] + pix * v["stride"] + c)
        print(f"LOCATE: first differing layer L{lo} {lay['name']} ({lay['type']}): {len(diff)} bytes differ, "
              f"first at pixel {pix} (y={y},x={x}) ch {c} got {res['got']} expected {res['expected']} addr {res['addr']:#x}")
    else:
        print(f"LOCATE: first differing layer L{lo} {lay['name']} ({lay['type']}): NPU error code {err:#04x}")
    save("locate", res)
    return res


def cmd_locate(L, a):
    pack, net = load_net(a)
    r = locate_first_bad(L, net, pack, a.vec, a.timeout)
    return {"pass": bool(r) and r.get("first_bad_layer") is None, **(r or {})}


def cmd_stopread(L, a):
    """Debug: run layers 0..stop on a full-dump image, read back any tensor, compare with the golden."""
    import numpy as np
    pack, net = load_net(a)
    d = pack / "vectors" / a.vec
    err, cyc, perf = run_frame(L, net, np.fromfile(d / "input_q.bin", np.int8), stop=a.stop, timeout=a.timeout)
    names = a.tensor or [net["layers"][a.stop]["output"]]
    res = {"stop": a.stop, "err": err, "cycles": cyc, "tensors": {}}
    for t in names:
        v = net["views"][t]
        got = read_view(L, v)
        f = d / f"{t}.bin"
        if f.exists():
            m = compare(t, got, golden(f, v), v["W"])
            res["tensors"][t] = {"mismatch_bytes": m}
            print(f"{t}: {'bit exact' if m == 0 else str(m) + ' bytes differ'}")
        else:
            got.tofile(Path(OUT) / f"{a.vec}_{t}.bin"); res["tensors"][t] = {"saved": True}
    res["pass"] = err == 0 and all(x.get("mismatch_bytes", 0) == 0 for x in res["tensors"].values())
    save("stopread", res)
    return res


def cmd_frame(L, a):
    """Real image: host_api preprocess -> board -> 9 heads -> host_api decode/NMS -> drawn PNG."""
    import numpy as np
    import cv2
    HA = _host_api(); HostModel, read_image = HA.HostModel, HA.read_image
    pack, net = load_net(a)
    hm = HostModel(size=pack_size(net))
    img = read_image(a.image)
    pre = hm.preprocess(img)
    err, cyc, perf = run_frame(L, net, pre.q, timeout=a.timeout)
    heads = {h: read_view(L, net["views"][h]).reshape(hm.head_shapes()[h]) for h in net["heads"]}
    dets = hm.postprocess(heads, pre.meta)
    out = Path(OUT); out.mkdir(parents=True, exist_ok=True)
    png = out / (Path(a.image).stem + "_v5.png")
    ok, buf = cv2.imencode(".png", hm.draw(img, dets, a.thr))
    png.write_bytes(buf.tobytes())
    res = {"image": a.image, "err": err, "cycles": cyc, "fps_at_93p75MHz": 93.75e6 / cyc if cyc else None,
           "detections": [d for d in dets if d["score"] >= a.thr], "png": str(png), "pass": err == 0}
    print(f"{a.image}: err={err} cycles={cyc} ({cyc / 93.75e6 * 1e3:.1f} ms @93.75MHz), "
          f"{len(res['detections'])} boxes >= {a.thr}, saved {png}")
    save("frame", res)
    return res


def _palette(c):
    import colorsys
    r, g, b = colorsys.hsv_to_rgb((c * 0.61803) % 1.0, 0.85, 0.95)
    return int(b * 255), int(g * 255), int(r * 255)


_FONT = None


def _cjk_font(px):
    """Pillow + a Windows CJK font if available (optional); None -> OpenCV fallback (English, drawn check mark)."""
    global _FONT
    if _FONT is None:
        _FONT = False
        try:
            from PIL import ImageFont
            for f in ("msyh.ttc", "simhei.ttf", "simsun.ttc"):
                p = Path(os.environ.get("WINDIR", r"C:\Windows")) / "Fonts" / f
                if p.is_file():
                    _FONT = (str(p), ImageFont); break
        except ImportError:
            pass
    return _FONT[1].truetype(_FONT[0], px) if _FONT else None


def put_text(img, x, y, text, color, scale=0.55, fallback=None):
    """Draw text with baseline y. Unicode (check mark, Chinese) via Pillow when available, else `fallback` via OpenCV.
    Returns the x after the text."""
    import cv2, numpy as np
    if text.startswith("✓"):              # fonts lack the check mark (msyh draws a box): draw it as lines
        h = int(14 * scale / 0.55)
        cv2.polylines(img, [np.array([[x, y - h // 2], [x + h // 3, y], [x + h, y - h]], np.int32)], False, color, 2, cv2.LINE_AA)
        x, text = x + h + 8, text[1:].lstrip()
        fallback = fallback[1:].lstrip() if fallback and fallback.startswith("✓") else fallback
    font = _cjk_font(int(round(scale * 40))) if any(ord(ch) > 127 for ch in text) else None
    if font is not None:
        from PIL import Image, ImageDraw
        pil = Image.fromarray(img[:, :, ::-1])
        d = ImageDraw.Draw(pil)
        top = y - int(round(scale * 40 * 0.85))
        d.text((x, top), text, font=font, fill=tuple(int(c) for c in color[::-1]))
        img[:] = np.asarray(pil)[:, :, ::-1]
        return x + int(d.textlength(text, font=font))
    text = fallback if fallback is not None else text
    cv2.putText(img, text, (x, y), cv2.FONT_HERSHEY_SIMPLEX, scale, color, 1, cv2.LINE_AA)
    return x + cv2.getTextSize(text, cv2.FONT_HERSHEY_SIMPLEX, scale, 1)[0][0]


def title_bar(width, lines, scale=0.55, min_scale=0.38):
    """Black bar with one or more title lines; each line shrinks to fit the width (never cut off)."""
    import cv2, numpy as np
    fitted = []
    for t in lines:
        s = scale
        while s > min_scale and cv2.getTextSize(t, cv2.FONT_HERSHEY_SIMPLEX, s, 1)[0][0] > width - 16:
            s -= 0.01
        while cv2.getTextSize(t, cv2.FONT_HERSHEY_SIMPLEX, s, 1)[0][0] > width - 16:   # still too wide: wrap
            cut = t.rfind(" ", 0, max(1, int(len(t) * (width - 16) / cv2.getTextSize(t, cv2.FONT_HERSHEY_SIMPLEX, s, 1)[0][0])))
            cut = cut if cut > 0 else len(t) // 2
            fitted.append((t[:cut], s)); t = t[cut:].lstrip()
        fitted.append((t, s))
    bar = np.zeros((10 + 24 * len(fitted), width, 3), np.uint8)
    for k, (t, s) in enumerate(fitted):
        cv2.putText(bar, t, (8, 25 + 24 * k), cv2.FONT_HERSHEY_SIMPLEX, s, (255, 255, 255), 1, cv2.LINE_AA)
    return bar


def draw_panel(img, dets, title, h=420, extra=None):
    """Resize to height h, draw boxes with 'class score', add a title bar (English, fitted to the panel width)."""
    import cv2, numpy as np
    s = h / img.shape[0]
    p = cv2.resize(img, (int(round(img.shape[1] * s)), h), interpolation=cv2.INTER_AREA)
    for d in dets:
        x1, y1, x2, y2 = [int(round(v * s)) for v in d["clipped_xyxy"]]
        col = _palette(d["class_index"])
        cv2.rectangle(p, (x1, y1), (x2, y2), col, 2)
        lab = f"{d['class_name']} {d['score']:.2f}"
        (tw, th), _ = cv2.getTextSize(lab, cv2.FONT_HERSHEY_SIMPLEX, 0.45, 1)
        ty = max(th + 4, y1)
        x1 = max(0, min(x1, p.shape[1] - tw - 4))           # keep the label inside the panel
        cv2.rectangle(p, (x1, ty - th - 4), (x1 + tw + 4, ty), col, -1)
        cv2.putText(p, lab, (x1 + 2, ty - 3), cv2.FONT_HERSHEY_SIMPLEX, 0.45, (0, 0, 0), 1, cv2.LINE_AA)
    return title_bar(p.shape[1], [title] + ([extra] if extra else [])), p


def triptych(panels):
    """Stack title bars to a common height above each panel, then place side by side."""
    import numpy as np
    hb = max(b.shape[0] for b, _ in panels)
    cols = [np.vstack([np.vstack([b, np.zeros((hb - b.shape[0], b.shape[1], 3), np.uint8)]), p]) for b, p in panels]
    return np.hstack(cols)


def demo_footer(width, cyc, ms, consistent, diff_bytes, err):
    """'Board: N cycles = x ms' + consistency: green check (Chinese text when Pillow is present), or red NO + bytes."""
    import numpy as np
    foot = np.zeros((40, width, 3), np.uint8)
    x = put_text(foot, 8, 27, f"Board: {cyc:,} cycles = {ms:.1f} ms" if cyc else "Board: no cycle count", (255, 255, 255))
    x += 28
    if err:
        put_text(foot, x, 27, f"NPU ERROR {err:#04x}", (60, 60, 255))
    elif consistent:
        put_text(foot, x, 27, "✓ 与整数参考一致", (80, 220, 80),
                 fallback="✓ matches integer reference")
    else:
        x = put_text(foot, x, 27, "NO", (60, 60, 255), scale=0.7)
        put_text(foot, x + 12, 27, f"差异 {diff_bytes} 字节" if diff_bytes is not None else "检测框不一致",
                 (60, 60, 255), fallback=(f"{diff_bytes} bytes differ" if diff_bytes is not None else "boxes differ"))
    return foot


def same_dets(a, b, tol_s=1e-5, tol_px=1e-2):
    return len(a) == len(b) and all(
        x["class_index"] == y["class_index"] and abs(x["score"] - y["score"]) <= tol_s and
        max(abs(u - v) for u, v in zip(x["bbox_xyxy"], y["bbox_xyxy"])) <= tol_px for x, y in zip(a, b))


def _host_api():
    for cand in (HERE.parent / "sw", HERE / "sw"):
        if (cand / "host_api.py").exists():
            sys.path.insert(0, str(cand)); break
    import host_api
    return host_api


def pack_size(net):
    """Input size of a net pack (net.json has no size field; Focus output H = size / 2)."""
    return 2 * net["views"][net["input"]]["H"]


def _photos(a, refs):
    if getattr(a, "image", None) or getattr(a, "dir", None):
        ps = [Path(x) for x in (a.image or [])]
        for d in (a.dir or []):
            ps += sorted(p for p in Path(d).iterdir() if p.suffix.lower() in (".jpg", ".jpeg", ".png", ".bmp"))
        return ps, False
    return [Path(x) for x in a.images] or sorted(refs.glob("*.jpg")), True


def cmd_demo(L, a):
    """Photos -> triptych PNG (original | PC float YOLOX-Nano | board INT8 NPU) + footer 'cycles = ms' and
    'consistent with the integer reference' (board heads vs PC integer golden, byte for byte).
    Default: the precomputed reference photos (no torch).  --image / --dir: any photo; the float boxes come from
    float_ref.py (needs torch CPU) and the integer reference from int_ref.py (numpy)."""
    import cv2, numpy as np
    HA = _host_api()
    pack, net = load_net(a)
    size = pack_size(net)
    refs = Path(a.refs) if a.refs else (DEFAULT_DEMO if size == 416 else DEFAULT_DEMO.with_name(f"{DEFAULT_DEMO.name}_{size}"))
    imgs, use_refs = _photos(a, refs)
    if not imgs:
        raise SystemExit(f"no demo photos in {refs}")
    hm = HA.HostModel(size=size)
    fr = ir = None
    out = Path(OUT); out.mkdir(parents=True, exist_ok=True)
    rows = []
    for ip in imgs:
        tag = ip.stem
        r = {"image": ip.name}
        try:
            img = HA.read_image(ip)
            pre = hm.preprocess(img)
            fref_p = refs / f"float_{tag}.json"
            if use_refs and fref_p.exists():
                fref = json.loads(fref_p.read_text(encoding="utf-8"))
                conf, nms, thr = fref["conf"], fref["nms"], fref["display_thr"]
                fdet, selection = fref["detections"], fref.get("selection", "")
            else:                                   # arbitrary photo: compute the float reference now
                if fr is None:
                    try:
                        import float_ref
                    except ImportError as e:
                        raise SystemExit(f"--image/--dir needs torch (CPU) for float_ref.py: {e}")
                    fr = float_ref.FloatRef(size)
                conf, nms, thr, selection = 0.001, 0.65, a.thr, "user photo"
                fdet = [d for d in fr.detect(img, conf, nms) if d["score"] >= thr]
            gd = pack / "vectors" / tag
            if (gd / "out.cls_preds.0.bin").exists() and (gd / "input_q.bin").exists() and                     np.array_equal(np.fromfile(gd / "input_q.bin", np.int8), pre.q.reshape(-1)):
                gold = {h: golden(gd / f"{h}.bin", net["views"][h]).reshape(hm.head_shapes()[h]) for h in net["heads"]}
                gsrc = "pack golden"
            else:
                if ir is None:
                    import int_ref
                    ir = int_ref.IntRef(size)
                gold, gsrc = ir.heads(pre.q), "int_ref (PC integer golden)"
            err, cyc, _ = run_frame(L, net, pre.q, timeout=a.timeout)
            heads = {h: read_view(L, net["views"][h]).reshape(hm.head_shapes()[h]) for h in net["heads"]}
            hb = int(sum(int((heads[h] != gold[h]).sum()) for h in net["heads"]))
            bdet = [d for d in hm.postprocess(heads, pre.meta, conf, nms) if d["score"] >= thr]
            gdet = [d for d in hm.postprocess(gold, pre.meta, conf, nms) if d["score"] >= thr]
            match = same_dets(bdet, gdet)
            consistent = err == 0 and hb == 0 and match
            ms = cyc / F_CLK * 1e3 if cyc else float("nan")
            extra = "random (unselected)" if selection.startswith("random") else None
            top = triptych([draw_panel(img, [], f"Original: {ip.name}", extra=extra),
                            draw_panel(img, fdet, f"PC float YOLOX-Nano: {len(fdet)} boxes (score >= {thr:.2f})"),
                            draw_panel(img, bdet, f"Board INT8 NPU {size}: {len(bdet)} boxes (score >= {thr:.2f})")])
            png = out / f"demo_{tag}.png"
            png.write_bytes(cv2.imencode(".png", np.vstack([top, demo_footer(top.shape[1], cyc, ms, consistent, hb, err)]))[1].tobytes())
            r.update(err=err, cycles=cyc, ms=round(ms, 2), consistent_with_int_ref=consistent, head_bytes_differ=hb,
                     boxes_match_int_ref=match, int_ref_source=gsrc, selection=selection, size=size,
                     board_boxes=len(bdet), float_boxes=len(fdet), png=str(png), ok=consistent)
            print(f"demo {ip.name}: {'PASS' if consistent else 'FAIL'} cycles={cyc} ({ms:.1f} ms @93.75MHz) "
                  f"board boxes={len(bdet)} float boxes={len(fdet)} head bytes differ={hb} [{gsrc}] -> {png.name}", flush=True)
        except SystemExit:
            raise
        except Exception as e:
            r.update(ok=False, exception=f"{type(e).__name__}: {e}"); print(f"FAIL demo {ip.name}: {r['exception']}")
        rows.append(r)
    res = {"size": size, "rows": rows, "pass": all(x["ok"] for x in rows), "note": "RTL计数/配置频率93.75MHz"}
    save("demo", res)
    print("DEMO", "PASS" if res["pass"] else "FAIL")
    return res


def cmd_baud(L, a):
    div = round(F_CLK / a.rate)
    L.reg_wr(P.R_BAUD, div)
    time.sleep(0.05)
    L.ser.baudrate = a.rate
    L.ser.reset_input_buffer()
    ok = L.xfer(P.PING).value == P.ID_V5HA
    print(f"baud {a.rate} (div {div}, actual {F_CLK / div:.0f}): {'OK' if ok else 'FAIL'}")
    print("KEY1 on the board restores the default divider (921600).")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", required=True)
    ap.add_argument("--baud", type=int, default=DEFAULT_BAUD)
    ap.add_argument("--udp-local", type=int, default=5006, help="local UDP port for --port udp:IP:PORT (0 = random)")
    ap.add_argument("--udp-drop", type=float, default=0.0, help="test only: drop this fraction of UDP datagrams")
    ap.add_argument("--window", type=int, default=1, help="UDP: WRITE/READ datagrams in flight (1..4; 1 = one by one)")
    ap.add_argument("--raw-dev", default=r"\Device\NPF_{F642E530-DD95-44EE-AC31-AF2B6E00B1EB}",
                    help="Npcap device for --port udpraw:IP:PORT (default: the test PC's, change on another PC)")
    ap.add_argument("--raw-src-mac", default="FC-5C-EE-DB-16-09"); ap.add_argument("--raw-src-ip", default="192.168.1.100")
    ap.add_argument("--raw-dst-mac", default="02-00-00-56-35-01")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("ping"); sub.add_parser("info")
    m = sub.add_parser("memtest"); m.add_argument("--mbytes", type=float, default=1.0)
    m.add_argument("--addr", type=lambda x: int(x, 0), default=0x01000000)
    m.add_argument("--seed", type=int, default=None)
    b = sub.add_parser("bench")
    b.add_argument("--outstanding", type=int, nargs="+", default=[1, 4])
    b.add_argument("--bursts", type=int, nargs="+", default=[16])
    l = sub.add_parser("load"); l.add_argument("file"); l.add_argument("--addr", type=lambda x: int(x, 0), required=True)
    d = sub.add_parser("dump"); d.add_argument("--addr", type=lambda x: int(x, 0), required=True)
    d.add_argument("--len", type=lambda x: int(x, 0), required=True); d.add_argument("--out", required=True)
    br = sub.add_parser("baud"); br.add_argument("rate", type=int)
    hb = sub.add_parser("hb"); hb.add_argument("--layers", type=int, nargs="*", default=[])
    hb.add_argument("--data", default=str(HERE / "hb_layers")); hb.add_argument("--timeout", type=float, default=120)
    ap.add_argument("--out", default=None, help="result directory")
    nl = sub.add_parser("netload"); nl.add_argument("--pack", default=str(DEFAULT_PACK))
    nv = sub.add_parser("netvec"); nv.add_argument("--pack", default=str(DEFAULT_PACK))
    nv.add_argument("--sets", default="fixed16,random64"); nv.add_argument("--limit", type=int, default=0)
    nv.add_argument("--perf", action="store_true"); nv.add_argument("--timeout", type=float, default=60)
    sr = sub.add_parser("stopread"); sr.add_argument("--pack", default=str(DEFAULT_PACK))
    sr.add_argument("--vec", default="000000074058"); sr.add_argument("--stop", type=int, required=True)
    sr.add_argument("--tensor", nargs="*", default=[]); sr.add_argument("--timeout", type=float, default=60)
    nv.add_argument("--vec", default="000000074058"); nv.add_argument("--no-locate", action="store_true")
    lc = sub.add_parser("locate"); lc.add_argument("--pack", default=str(DEFAULT_PACK))
    lc.add_argument("--vec", default="000000074058"); lc.add_argument("--timeout", type=float, default=60)
    dm = sub.add_parser("demo"); dm.add_argument("images", nargs="*"); dm.add_argument("--pack", default=str(DEFAULT_PACK))
    dm.add_argument("--refs", default=None, help="reference dir (default demo/ or reports/hd_demo[_320] by pack size)")
    dm.add_argument("--image", action="append", help="any photo (repeatable); float boxes via float_ref.py (torch)")
    dm.add_argument("--dir", action="append", help="all photos in a directory (repeatable)")
    dm.add_argument("--thr", type=float, default=0.3); dm.add_argument("--timeout", type=float, default=60)
    fr = sub.add_parser("frame"); fr.add_argument("image"); fr.add_argument("--pack", default=str(DEFAULT_PACK))
    fr.add_argument("--thr", type=float, default=0.3); fr.add_argument("--timeout", type=float, default=60)
    a = ap.parse_args()
    global OUT
    if a.out:
        OUT = Path(a.out)
    if getattr(a, "seed", 0) is None:
        a.seed = random.SystemRandom().randrange(1 << 30)
    L = Link(a.port, a.baud, udp_local=a.udp_local, udp_drop=a.udp_drop, window=a.window,
             raw=dict(dev=a.raw_dev, src_mac=a.raw_src_mac, dst_mac=a.raw_dst_mac, src_ip=a.raw_src_ip))
    if a.cmd == "ping":
        r = L.xfer(P.PING); print(f"ID {r.value:#x} {'V5HA OK' if r.value == P.ID_V5HA else 'unexpected'}")
        sys.exit(0 if r.value == P.ID_V5HA else 1)
    res = {"info": cmd_info, "memtest": cmd_memtest, "bench": cmd_bench, "load": cmd_load,
           "dump": cmd_dump, "baud": cmd_baud, "hb": cmd_hb, "netload": cmd_netload, "netvec": cmd_netvec,
           "stopread": cmd_stopread, "frame": cmd_frame, "locate": cmd_locate, "demo": cmd_demo}[a.cmd](L, a)
    if isinstance(res, dict) and res.get("pass") is False:
        sys.exit(1)


if __name__ == "__main__":
    main()
