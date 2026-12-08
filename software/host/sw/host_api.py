"""V5 PC-side host interface for yolo_host.py (pure software: numpy + cv2, no torch).

Preprocess (before the board) and decode/NMS (after the board) for the selected V5 scheme
shared_layer_shr1_p999_stemch / INT8 head.  It reuses the exact functions used for the
COCO AP evaluation (coco_data.letterbox, host_decode.*), so the PC side is identical to the
evaluated pipeline.  Formats: docs/V5_host_interface.md.

    import sys; sys.path.insert(0, r"F:\\南邮\\嵌入式比赛\\npu_accel_v5\\sw")
    from host_api import HostModel, read_image
    hm  = HostModel(size=416)                 # or size=320; reads evidence/vectors[_320]/params/layers.json
    pre = hm.preprocess(read_image(path))     # pre.q: int8 [S/2][S/2][12] HWC -> board input (208 or 160)
    board_in = pre.q.tobytes()                # 519,168 bytes
    heads = hm.split_heads(raw_bytes)         # 9 INT8 head tensors read back from the board
    dets  = hm.postprocess(heads, pre.meta)   # boxes in original-image pixels
"""
from __future__ import annotations

import json
from dataclasses import dataclass, field
from pathlib import Path

import cv2
import numpy as np

import host_decode as H
from coco_data import letterbox

V5 = Path(__file__).resolve().parents[1]
VEC = V5 / "evidence" / "vectors"

# COCO 80 classes in YOLOX order (class index 0..79) and their COCO category ids
COCO_NAMES = (
    "person", "bicycle", "car", "motorcycle", "airplane", "bus", "train", "truck", "boat", "traffic light",
    "fire hydrant", "stop sign", "parking meter", "bench", "bird", "cat", "dog", "horse", "sheep", "cow",
    "elephant", "bear", "zebra", "giraffe", "backpack", "umbrella", "handbag", "tie", "suitcase", "frisbee",
    "skis", "snowboard", "sports ball", "kite", "baseball bat", "baseball glove", "skateboard", "surfboard",
    "tennis racket", "bottle", "wine glass", "cup", "fork", "knife", "spoon", "bowl", "banana", "apple",
    "sandwich", "orange", "broccoli", "carrot", "hot dog", "pizza", "donut", "cake", "chair", "couch",
    "potted plant", "bed", "dining table", "toilet", "tv", "laptop", "mouse", "remote", "keyboard", "cell phone",
    "microwave", "oven", "toaster", "sink", "refrigerator", "book", "clock", "vase", "scissors", "teddy bear",
    "hair drier", "toothbrush")
COCO_IDS = (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 27, 28, 31,
            32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57,
            58, 59, 60, 61, 62, 63, 64, 65, 67, 70, 72, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82, 84, 85, 86, 87,
            88, 89, 90)
HEAD_ORDER = tuple(f"out.{p}.{k}" for k in range(3) for p in ("reg_preds", "obj_preds", "cls_preds"))
HEAD_CH = {"reg_preds": 4, "obj_preds": 1, "cls_preds": 80}
STRIDES = (8, 16, 32)


def read_image(path) -> np.ndarray:
    """BGR uint8 HWC; safe for non-ASCII (Chinese) paths."""
    img = cv2.imdecode(np.fromfile(str(path), np.uint8), cv2.IMREAD_COLOR)
    if img is None:
        raise FileNotFoundError(path)
    return img


def letterbox_input(img_bgr: np.ndarray, size: int) -> tuple[np.ndarray, dict]:
    """Shared by HostModel (INT8 board input) and float_ref (float reference): uint8 [S][S][3] + meta."""
    if img_bgr.dtype != np.uint8 or img_bgr.ndim != 3 or img_bgr.shape[2] != 3:
        raise TypeError("expect uint8 BGR HxWx3 (cv2 order)")
    lb = letterbox(img_bgr, size)                               # uint8 [S][S][3], pad 114, top-left
    r = min(size / img_bgr.shape[0], size / img_bgr.shape[1])
    return lb, {"ratio": r, "orig_hw": img_bgr.shape[:2], "size": size}


def dets_from_levels(levels: list, meta: dict, conf: float = 0.001, nms: float = 0.65) -> list[dict]:
    """Float head levels (reg[4,H,W], obj[1,H,W], cls[80,H,W]) x3 -> decode + class-aware NMS -> boxes in
    original-image pixels.  Used by HostModel.postprocess and float_ref, so both decode identically."""
    dets = H.postprocess(H.decode(levels), conf, nms)
    r = meta["ratio"]
    h, w = meta["orig_hw"]
    out = []
    for x1, y1, x2, y2, s, c in dets:
        c = int(c)
        out.append({"bbox_xyxy": [float(x1 / r), float(y1 / r), float(x2 / r), float(y2 / r)],
                    "score": float(s), "class_index": c, "category_id": COCO_IDS[c], "class_name": COCO_NAMES[c],
                    "clipped_xyxy": [float(np.clip(x1 / r, 0, w)), float(np.clip(y1 / r, 0, h)),
                                     float(np.clip(x2 / r, 0, w)), float(np.clip(y2 / r, 0, h))]})
    return out


@dataclass
class PreInput:
    q: np.ndarray                   # int8 [S/2][S/2][12] HWC, Focus order TL,BL,TR,BR x BGR, q = pixel >> 1
    meta: dict = field(default_factory=dict)


def vectors_dir_for(size: int) -> Path:
    """416 -> evidence/vectors (unchanged); other sizes -> evidence/vectors_<size> (export_vectors.py --size)."""
    return VEC if size == 416 else VEC.parent / f"vectors_{size}"


class HostModel:
    def __init__(self, vectors_dir: Path | str | None = None, size: int | None = None):
        """size selects the exported parameter set (416 or 320); vectors_dir overrides the location."""
        vec = Path(vectors_dir) if vectors_dir is not None else vectors_dir_for(416 if size is None else int(size))
        man = json.loads((vec / "manifest.json").read_text(encoding="utf-8"))
        self.size = int(man["size"])
        if size is not None and self.size != int(size):
            raise ValueError(f"{vec} holds size {self.size}, requested {size}")
        self.cfg = man["cfg"]
        if self.cfg["input"] != "shr1" or man["head"] != "int8":
            raise ValueError(f"host_api expects input shr1 / INT8 head, manifest has {self.cfg} {man['head']}")
        layers = json.loads((vec / "params" / "layers.json").read_text(encoding="utf-8"))["layers"]
        pred = {L["name"]: L for L in layers if L["type"] == "pred"}
        # head INT8 -> float: x = q * s_out (per tensor)
        self.head_scale = {f"out.{n.split('.')[1]}.{n.split('.')[2]}": float(pred[n]["s_out"]) for n in pred}
        self.grids = [self.size // s for s in STRIDES]

    # ------------------------------------------------------------------ before the board
    def preprocess(self, img_bgr: np.ndarray) -> PreInput:
        lb, meta = letterbox_input(img_bgr, self.size)
        f = np.concatenate([lb[::2, ::2], lb[1::2, ::2], lb[::2, 1::2], lb[1::2, 1::2]], axis=2)   # HWC 12
        q = (f >> 1).astype(np.int8)                            # 0..127
        return PreInput(np.ascontiguousarray(q), dict(meta, input_scale=2.0))

    # ------------------------------------------------------------------ after the board
    def head_shapes(self) -> dict:
        return {n: (self.grids[int(n[-1])], self.grids[int(n[-1])], HEAD_CH[n.split(".")[1]]) for n in HEAD_ORDER}

    def split_heads(self, raw: bytes) -> dict:
        """One contiguous buffer = 9 dense HWC INT8 tensors in HEAD_ORDER (3,549 x 85 = 301,665 B at 416; 2,100 x 85 = 178,500 B at 320)."""
        out, off = {}, 0
        for n, shp in self.head_shapes().items():
            k = int(np.prod(shp))
            out[n] = np.frombuffer(raw, np.int8, k, off).reshape(shp)
            off += k
        if off != len(raw):
            raise ValueError(f"expected {off} bytes, got {len(raw)}")
        return out

    def dequant(self, heads: dict) -> list:
        """INT8 HWC heads -> per level (reg[4,H,W], obj[1,H,W], cls[80,H,W]) float."""
        levels = []
        for k in range(3):
            trip = []
            for p in ("reg_preds", "obj_preds", "cls_preds"):
                n = f"out.{p}.{k}"
                q = np.asarray(heads[n])
                if q.dtype not in (np.int8, np.int64, np.int32) or q.shape != self.head_shapes()[n]:
                    raise ValueError(f"{n}: need integer {self.head_shapes()[n]} HWC, got {q.dtype} {q.shape}")
                trip.append(q.astype(np.float64).transpose(2, 0, 1) * self.head_scale[n])
            levels.append(tuple(trip))
        return levels

    def postprocess(self, heads: dict, meta: dict, conf: float = 0.001, nms: float = 0.65) -> list[dict]:
        """Decode + class-aware NMS (same as AP evaluation); boxes in original-image pixels."""
        return dets_from_levels(self.dequant(heads), meta, conf, nms)

    @staticmethod
    def to_coco(dets: list[dict], image_id: int) -> list[dict]:
        return [{"image_id": int(image_id), "category_id": d["category_id"], "score": d["score"],
                 "bbox": [d["bbox_xyxy"][0], d["bbox_xyxy"][1], d["bbox_xyxy"][2] - d["bbox_xyxy"][0],
                          d["bbox_xyxy"][3] - d["bbox_xyxy"][1]]} for d in dets]

    @staticmethod
    def draw(img_bgr: np.ndarray, dets: list[dict], thr: float = 0.3) -> np.ndarray:
        out = img_bgr.copy()
        for d in dets:
            if d["score"] < thr:
                continue
            x1, y1, x2, y2 = map(int, d["clipped_xyxy"])
            cv2.rectangle(out, (x1, y1), (x2, y2), (0, 255, 0), 2)
            cv2.putText(out, f"{d['class_name']} {d['score']:.2f}", (x1, max(0, y1 - 4)),
                        cv2.FONT_HERSHEY_SIMPLEX, 0.5, (0, 255, 0), 1)
        return out


def load_vector_tensor(img_tag: str, name: str, vectors_dir: Path | str = VEC) -> np.ndarray:
    """(vectors_dir: evidence/vectors for 416, vectors_dir_for(320) for 320)"""
    """Read an exported int8 tensor (tensors/<img>/<name>.hex, one element per line) with its manifest shape."""
    vec = Path(vectors_dir)
    man = json.loads((vec / "manifest.json").read_text(encoding="utf-8"))
    ent = man["per_image"][img_tag]
    meta = ent["input"] if name == "input_q" else next(t for t in ent["tensors"] if t["name"] == name)
    vals = np.array([int(x, 16) for x in (vec / meta["element_file"]).read_text().split()], np.int64)
    return ((vals + 128) % 256 - 128).astype(np.int8).reshape(meta["shape"])
