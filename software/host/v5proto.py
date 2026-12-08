"""V5 host-link protocol (shared by yolo_host.py on the board and the RTL sim).

Request : A5 5A | cmd | tag | addr u32 | len u32 | payload | crc32 u32
Response: A5 5A | cmd|0x80 | tag | status | value u32 | payload | crc32 u32
CRC32 = zlib.crc32 (IEEE, reflected) over cmd .. end of payload. Little endian.
"""
import struct, zlib

SYNC = b"\xA5\x5A"
PING, WRITE, READ, REGRD, REGWR, DDRCRC = 0x01, 0x02, 0x03, 0x05, 0x06, 0x08
BUF_BYTES = 4096
STATUS = {0: "ok", 1: "crc", 2: "bad_cmd", 3: "bad_addr_len", 4: "ddr_resp", 5: "busy"}
ID_V5HA = 0x56354841

# register map (npu_v5_uart_top.v)
R_ID, R_BUILD, R_STATUS, R_BAUD, R_CYC_LO, R_CYC_HI, R_DMA_CFG = 0x00, 0x04, 0x08, 0x0C, 0x10, 0x14, 0x18
R_LINK0, R_LINK1, R_LINK2, R_STAT_AR, R_STAT_AW, R_RLAT = 0x1C, 0x20, 0x24, 0x28, 0x2C, 0x30
R_B_MODE, R_B_START, R_B_BASE_A, R_B_BASE_B, R_B_CHUNK, R_B_STRIDE, R_B_COUNT, R_B_SEED = \
    0x40, 0x44, 0x48, 0x4C, 0x50, 0x54, 0x58, 0x5C
R_B_STATUS, R_B_CYCLES, R_B_ERR, R_B_RD, R_B_WR = 0x60, 0x64, 0x68, 0x6C, 0x70
R_SCRATCH, R_CLEAR = 0x80, 0x84


def request(cmd, tag, addr=0, length=0, payload=b"", corrupt=False):
    body = struct.pack("<BBII", cmd, tag & 0xFF, addr, length) + payload
    crc = zlib.crc32(body) & 0xFFFFFFFF
    if corrupt:
        crc ^= 0x00010000
    return SYNC + body + struct.pack("<I", crc)


def regwr(tag, reg, value):
    return request(REGWR, tag, reg, 4, struct.pack("<I", value & 0xFFFFFFFF))


def payload_len(cmd, status, value):
    return value if (cmd == READ and status == 0) else 0


class Response:
    def __init__(self, cmd, tag, status, value, payload, crc_ok):
        self.cmd, self.tag, self.status, self.value = cmd, tag, status, value
        self.payload, self.crc_ok = payload, crc_ok

    def __repr__(self):
        return (f"Resp(cmd={self.cmd:#x} tag={self.tag} st={STATUS.get(self.status, self.status)} "
                f"val={self.value:#x} pay={len(self.payload)} crc_ok={self.crc_ok})")


def parse_stream(data):
    """Split a captured byte stream into Responses (raises on garbage)."""
    out, i = [], 0
    while i < len(data):
        if data[i:i + 2] != SYNC:
            raise ValueError(f"no sync at {i}")
        cmd, tag, status, value = struct.unpack_from("<BBBI", data, i + 2)
        n = payload_len(cmd & 0x7F, status, value)
        body = data[i + 2:i + 9 + n]
        crc, = struct.unpack_from("<I", data, i + 9 + n)
        out.append(Response(cmd & 0x7F, tag, status, value, bytes(data[i + 9:i + 9 + n]),
                            (zlib.crc32(body) & 0xFFFFFFFF) == crc))
        i += 13 + n
    return out


def read_response(read_exact):
    """Read one response using read_exact(n) -> bytes (board transport)."""
    hunt = b""
    while hunt != SYNC:
        b = read_exact(1)
        hunt = (hunt + b)[-2:]
    hdr = read_exact(7)
    cmd, tag, status, value = struct.unpack("<BBBI", hdr)
    n = payload_len(cmd & 0x7F, status, value)
    pay = read_exact(n) if n else b""
    crc, = struct.unpack("<I", read_exact(4))
    return Response(cmd & 0x7F, tag, status, value, pay,
                    (zlib.crc32(hdr + pay) & 0xFFFFFFFF) == crc)
