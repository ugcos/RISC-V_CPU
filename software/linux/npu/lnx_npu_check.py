"""PC side of the Linux-started inference check (docs/soc/linux_npu_eth_board.md section 4). Copy next to the
unchanged yolo_host.py / v5proto.py of board_pack_eth_v2_fast and run there, after netload of the same pack:
  python lnx_npu_check.py --port udpraw:192.168.1.11:5005 --pack net_pack_320 --vec 000000074058
Steps: upload the vector's input_q, poison the 9 head views (0xEE); you run on the Linux console
  /tmp/n claim            -> this script checks that its DMA command now answers busy (status 5)
  /tmp/n run 0x100000 0 <last_layer>; /tmp/n release
then the heads are read back and compared byte for byte with the pack's golden (same rule as yolo_host netvec).
Exit 0 = PASS. No protocol change: only PING/REGRD/WRITE/READ of the existing v5proto."""
import argparse
import sys

import numpy as np

import v5proto as P
import yolo_host as Y


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", required=True)
    ap.add_argument("--pack", default="net_pack_320")
    ap.add_argument("--vec", default="000000074058")
    ap.add_argument("--raw-dev", default=r"\Device\NPF_{F642E530-DD95-44EE-AC31-AF2B6E00B1EB}")
    ap.add_argument("--raw-src-mac", default="FC-5C-EE-DB-16-09"); ap.add_argument("--raw-src-ip", default="192.168.1.100")
    ap.add_argument("--raw-dst-mac", default="02-00-00-56-35-01")
    a = ap.parse_args()
    L = Y.Link(a.port, Y.DEFAULT_BAUD, udp_local=5006, udp_drop=0.0, window=1,
               raw=dict(dev=a.raw_dev, src_mac=a.raw_src_mac, dst_mac=a.raw_dst_mac, src_ip=a.raw_src_ip))
    integ = L.reg_rd(0x1C4)
    print(f"ID {L.xfer(P.PING).value:#x} INTEG {integ:#x} OWNER {L.reg_rd(0x1C0):#x}")
    if integ != 0x4C4E4531:
        sys.exit("not the Linux+NPU SoC bitstream (INTEG_ID)")
    pack, net = Y.load_net(a)
    d = pack / "vectors" / a.vec
    L.write(net["views"][net["input"]]["base"], np.fromfile(d / "input_q.bin", np.int8).tobytes())
    for h in net["heads"]:
        v = net["views"][h]
        lo = v["base"] - v["base"] % 32
        L.write(lo, b"\xEE" * (((v["base"] % 32) + v["H"] * v["W"] * v["stride"] + 31) // 32 * 32))
    print(f"input and poisoned heads uploaded. On the Linux console: /tmp/n claim   (then press Enter here)")
    input()
    try:
        L.xfer(P.READ, 0x00100000, 32, expect_status=5)
        print("busy while Linux owns the NPU: OK")
    except RuntimeError as e:
        sys.exit(f"expected busy while Linux owns the NPU: {e}")
    print(f"On Linux: /tmp/n run 0x100000 0 {net['last_layer']} ; /tmp/n release   (then press Enter here)")
    input()
    if L.reg_rd(0x1C0) & 1:
        sys.exit("Linux still owns the NPU")
    mism = 0
    for h in net["heads"]:
        v = net["views"][h]
        mism += Y.compare(f"{a.vec} {h}", Y.read_view(L, v), Y.golden(d / f"{h}.bin", v), v["W"])
    st = L.reg_rd(0x110)
    print(f"NPU status {st:#x} cycles {L.reg_rd(0x118)} mismatch_bytes {mism}")
    ok = mism == 0 and ((st >> 8) & 0xFF) == 0
    print("LNX_NPU_CHECK", "PASS" if ok else "FAIL")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
