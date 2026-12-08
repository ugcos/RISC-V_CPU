"""Check that every upload of a board-pack model (net.json "uploads") is still intact in the NPU DDR.

    python check_model_crc.py --pack-dir <board_pack_eth_v2_fast> [--pack net_pack_320] [--port udpraw:192.168.1.11:5005]

Read-only: DDRCRC per upload (whole 32-byte lines), and for a mismatch a READ of that upload to list the differing
byte ranges. Reuses the pack's unchanged yolo_host.Link (same link options as yolo_host.py)."""
import argparse
import json
import sys
import zlib
from pathlib import Path


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pack-dir", type=Path, required=True); ap.add_argument("--pack", default="net_pack_320")
    ap.add_argument("--port", default="udpraw:192.168.1.11:5005"); ap.add_argument("--udp-local", type=int, default=5006)
    ap.add_argument("--raw-dev", default=r"\Device\NPF_{F642E530-DD95-44EE-AC31-AF2B6E00B1EB}")
    ap.add_argument("--raw-src-mac", default="FC-5C-EE-DB-16-09"); ap.add_argument("--raw-src-ip", default="192.168.1.100")
    ap.add_argument("--raw-dst-mac", default="02-00-00-56-35-01")
    a = ap.parse_args()
    sys.path.insert(0, str(a.pack_dir))
    import yolo_host as Y
    L = Y.Link(a.port, 921600, udp_local=a.udp_local, udp_drop=0.0, window=1,
               raw=dict(dev=a.raw_dev, src_mac=a.raw_src_mac, dst_mac=a.raw_dst_mac, src_ip=a.raw_src_ip))
    pack = a.pack_dir / a.pack
    net = json.loads((pack / "net.json").read_text(encoding="utf-8"))
    bad = 0
    for u in net["uploads"]:
        data = (pack / u["file"]).read_bytes()
        n = len(data) // 32 * 32
        if n == 0:
            continue
        if L.ddr_crc(u["addr"], n) == zlib.crc32(data[:n]) & 0xFFFFFFFF:
            continue
        bad += 1
        got = L.read(u["addr"], n)
        diff = [i for i in range(n) if got[i] != data[i]]
        runs, s = [], diff[0]
        for p, q in zip(diff, diff[1:] + [None]):
            if q != p + 1:
                runs.append((s, p)); s = q
        print(f"BAD {u['file']} addr {u['addr']:#x} len {len(data)}: {len(diff)} bytes differ, ranges "
              + ", ".join(f"{u['addr'] + x:#x}-{u['addr'] + y:#x}" for x, y in runs[:8]) + (" ..." if len(runs) > 8 else ""))
    print(f"MODEL {'OK' if bad == 0 else 'CORRUPT'}: {len(net['uploads'])} uploads, {bad} bad")
    return 0 if bad == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
