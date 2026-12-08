"""Float32 YOLOX-Nano reference for arbitrary photos (minimal deps: torch CPU, numpy, opencv).

Self-contained model definition (same module names as the official checkpoint, so
yolox_nano.pth loads with strict=True; architecture follows YOLOX-main, Apache-2.0,
exps/default/yolox_nano.py: depth 0.33, width 0.25, depthwise=True, SiLU, BN eps 1e-3).
No YOLOX package import.  Pre- and post-processing are host_api's own functions
(letterbox_input, dets_from_levels), i.e. identical to the board/INT8 path.

    from float_ref import FloatRef
    fr = FloatRef(size=416)                  # default weights: YOLOX/YOLOX-main/weights/yolox_nano.pth
    dets = fr.detect(read_image(path))       # same dict format as HostModel.postprocess

CLI:  python float_ref.py --image a.jpg [--size 320] [--weights yolox_nano.pth] [--thr 0.3]
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

import numpy as np
import torch
import torch.nn as nn

from host_api import dets_from_levels, letterbox_input, read_image

DEFAULT_WEIGHTS_CANDIDATES = (
    Path(__file__).resolve().parent / "yolox_nano.pth",
    Path(__file__).resolve().parents[2] / "YOLOX" / "YOLOX-main" / "weights" / "yolox_nano.pth",
)


class BaseConv(nn.Module):
    def __init__(self, cin, cout, k, s, groups=1, act=True):
        super().__init__()
        self.conv = nn.Conv2d(cin, cout, k, s, (k - 1) // 2, groups=groups, bias=False)
        self.bn = nn.BatchNorm2d(cout, eps=1e-3, momentum=0.03)
        self.act = nn.SiLU(inplace=True) if act else nn.Identity()

    def forward(self, x):
        return self.act(self.bn(self.conv(x)))


class DWConv(nn.Module):
    def __init__(self, cin, cout, k, s=1):
        super().__init__()
        self.dconv = BaseConv(cin, cin, k, s, groups=cin)
        self.pconv = BaseConv(cin, cout, 1, 1)

    def forward(self, x):
        return self.pconv(self.dconv(x))


class Bottleneck(nn.Module):
    def __init__(self, cin, cout, shortcut):
        super().__init__()
        self.conv1 = BaseConv(cin, cout, 1, 1)
        self.conv2 = DWConv(cout, cout, 3, 1)
        self.use_add = shortcut and cin == cout

    def forward(self, x):
        y = self.conv2(self.conv1(x))
        return y + x if self.use_add else y


class CSPLayer(nn.Module):
    def __init__(self, cin, cout, n, shortcut=True):
        super().__init__()
        h = int(cout * 0.5)
        self.conv1 = BaseConv(cin, h, 1, 1)
        self.conv2 = BaseConv(cin, h, 1, 1)
        self.conv3 = BaseConv(2 * h, cout, 1, 1)
        self.m = nn.Sequential(*[Bottleneck(h, h, shortcut) for _ in range(n)])

    def forward(self, x):
        return self.conv3(torch.cat((self.m(self.conv1(x)), self.conv2(x)), 1))


class SPPBottleneck(nn.Module):
    def __init__(self, cin, cout, ks=(5, 9, 13)):
        super().__init__()
        h = cin // 2
        self.conv1 = BaseConv(cin, h, 1, 1)
        self.m = nn.ModuleList([nn.MaxPool2d(k, 1, k // 2) for k in ks])
        self.conv2 = BaseConv(h * (len(ks) + 1), cout, 1, 1)

    def forward(self, x):
        x = self.conv1(x)
        return self.conv2(torch.cat([x] + [m(x) for m in self.m], 1))


class Focus(nn.Module):
    def __init__(self, cin, cout, k):
        super().__init__()
        self.conv = BaseConv(cin * 4, cout, k, 1)

    def forward(self, x):
        return self.conv(torch.cat((x[..., ::2, ::2], x[..., 1::2, ::2], x[..., ::2, 1::2], x[..., 1::2, 1::2]), 1))


class CSPDarknet(nn.Module):
    def __init__(self):
        super().__init__()
        c, d = 16, 1                     # int(0.25*64), max(round(0.33*3), 1)
        self.stem = Focus(3, c, 3)
        self.dark2 = nn.Sequential(DWConv(c, c * 2, 3, 2), CSPLayer(c * 2, c * 2, d))
        self.dark3 = nn.Sequential(DWConv(c * 2, c * 4, 3, 2), CSPLayer(c * 4, c * 4, d * 3))
        self.dark4 = nn.Sequential(DWConv(c * 4, c * 8, 3, 2), CSPLayer(c * 8, c * 8, d * 3))
        self.dark5 = nn.Sequential(DWConv(c * 8, c * 16, 3, 2), SPPBottleneck(c * 16, c * 16),
                                   CSPLayer(c * 16, c * 16, d, shortcut=False))

    def forward(self, x):
        x = self.dark2(self.stem(x))
        d3 = self.dark3(x)
        d4 = self.dark4(d3)
        return d3, d4, self.dark5(d4)


class YOLOPAFPN(nn.Module):
    def __init__(self):
        super().__init__()
        self.backbone = CSPDarknet()
        c0, c1, c2, n = 64, 128, 256, 1
        self.upsample = nn.Upsample(scale_factor=2, mode="nearest")
        self.lateral_conv0 = BaseConv(c2, c1, 1, 1)
        self.C3_p4 = CSPLayer(2 * c1, c1, n, False)
        self.reduce_conv1 = BaseConv(c1, c0, 1, 1)
        self.C3_p3 = CSPLayer(2 * c0, c0, n, False)
        self.bu_conv2 = DWConv(c0, c0, 3, 2)
        self.C3_n3 = CSPLayer(2 * c0, c1, n, False)
        self.bu_conv1 = DWConv(c1, c1, 3, 2)
        self.C3_n4 = CSPLayer(2 * c1, c2, n, False)

    def forward(self, x):
        x2, x1, x0 = self.backbone(x)
        fpn_out0 = self.lateral_conv0(x0)
        f_out0 = self.C3_p4(torch.cat([self.upsample(fpn_out0), x1], 1))
        fpn_out1 = self.reduce_conv1(f_out0)
        pan_out2 = self.C3_p3(torch.cat([self.upsample(fpn_out1), x2], 1))
        pan_out1 = self.C3_n3(torch.cat([self.bu_conv2(pan_out2), fpn_out1], 1))
        pan_out0 = self.C3_n4(torch.cat([self.bu_conv1(pan_out1), fpn_out0], 1))
        return pan_out2, pan_out1, pan_out0


class YOLOXHead(nn.Module):
    def __init__(self, num_classes=80):
        super().__init__()
        hc = 64
        self.stems = nn.ModuleList([BaseConv(c, hc, 1, 1) for c in (64, 128, 256)])
        self.cls_convs = nn.ModuleList([nn.Sequential(DWConv(hc, hc, 3), DWConv(hc, hc, 3)) for _ in range(3)])
        self.reg_convs = nn.ModuleList([nn.Sequential(DWConv(hc, hc, 3), DWConv(hc, hc, 3)) for _ in range(3)])
        self.cls_preds = nn.ModuleList([nn.Conv2d(hc, num_classes, 1) for _ in range(3)])
        self.reg_preds = nn.ModuleList([nn.Conv2d(hc, 4, 1) for _ in range(3)])
        self.obj_preds = nn.ModuleList([nn.Conv2d(hc, 1, 1) for _ in range(3)])

    def forward(self, feats):
        """-> per level (reg [B,4,H,W], obj [B,1,H,W], cls [B,80,H,W]), raw (no sigmoid / decode)."""
        out = []
        for k, x in enumerate(feats):
            x = self.stems[k](x)
            r = self.reg_convs[k](x)
            out.append((self.reg_preds[k](r), self.obj_preds[k](r), self.cls_preds[k](self.cls_convs[k](x))))
        return out


class YOLOXNano(nn.Module):
    def __init__(self):
        super().__init__()
        self.backbone = YOLOPAFPN()
        self.head = YOLOXHead()

    def forward(self, x):
        return self.head(self.backbone(x))


def find_weights(path=None) -> Path:
    for p in ([Path(path)] if path else []) + list(DEFAULT_WEIGHTS_CANDIDATES):
        if p.is_file():
            return p
    raise FileNotFoundError("yolox_nano.pth not found; pass --weights (official YOLOX-Nano checkpoint)")


class FloatRef:
    def __init__(self, size: int = 416, weights=None):
        self.size = int(size)
        self.weights = find_weights(weights)
        ck = torch.load(str(self.weights), map_location="cpu", weights_only=False)
        self.model = YOLOXNano().eval()
        self.model.load_state_dict(ck["model"] if "model" in ck else ck, strict=True)

    @torch.no_grad()
    def levels(self, img_bgr: np.ndarray):
        lb, meta = letterbox_input(img_bgr, self.size)          # same letterbox as the board path
        x = torch.from_numpy(np.ascontiguousarray(lb.transpose(2, 0, 1), np.float32))[None]
        out = self.model(x)
        return [tuple(t[0].numpy() for t in lv) for lv in out], meta

    def detect(self, img_bgr: np.ndarray, conf: float = 0.001, nms: float = 0.65) -> list[dict]:
        lv, meta = self.levels(img_bgr)
        return dets_from_levels(lv, meta, conf, nms)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--image", required=True)
    ap.add_argument("--size", type=int, default=416)
    ap.add_argument("--weights", default=None)
    ap.add_argument("--thr", type=float, default=0.3)
    a = ap.parse_args()
    fr = FloatRef(a.size, a.weights)
    dets = [d for d in fr.detect(read_image(a.image)) if d["score"] >= a.thr]
    print(json.dumps({"image": a.image, "size": a.size, "weights": str(fr.weights), "detections": dets}, indent=1))


if __name__ == "__main__":
    sys.exit(main())
