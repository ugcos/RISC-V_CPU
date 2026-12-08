"""Host-side float decode + NMS for YOLOX head outputs (not in hardware scope).

Input: per level k (strides 8/16/32) float arrays reg [4,H,W], obj [1,H,W], cls [80,H,W]
(raw logits / raw box regressions, i.e. the prediction-conv outputs).
Matches YOLOXHead.decode_outputs + yolox.utils.postprocess + COCOEvaluator.convert_to_coco_format.
"""
from __future__ import annotations

import numpy as np

STRIDES = (8, 16, 32)


def sigmoid(x: np.ndarray) -> np.ndarray:
    return 1.0 / (1.0 + np.exp(-x))


def decode(levels: list[tuple[np.ndarray, np.ndarray, np.ndarray]]) -> np.ndarray:
    """-> [A, 85] float32: cx, cy, w, h (input pixels), obj prob, 80 class probs."""
    rows = []
    for (reg, obj, cls), stride in zip(levels, STRIDES):
        h, w = reg.shape[1:]
        yv, xv = np.meshgrid(np.arange(h), np.arange(w), indexing="ij")
        reg = reg.reshape(4, -1).T.astype(np.float32)
        out = np.empty((h * w, 85), np.float32)
        out[:, 0] = (reg[:, 0] + xv.reshape(-1)) * stride
        out[:, 1] = (reg[:, 1] + yv.reshape(-1)) * stride
        out[:, 2:4] = np.exp(reg[:, 2:4]) * stride
        out[:, 4] = sigmoid(obj.reshape(-1).astype(np.float32))
        out[:, 5:] = sigmoid(cls.reshape(80, -1).T.astype(np.float32))
        rows.append(out)
    return np.concatenate(rows, 0)


def nms(boxes: np.ndarray, scores: np.ndarray, thr: float) -> np.ndarray:
    """Greedy NMS (torchvision semantics: suppress IoU > thr, area without +1)."""
    x1, y1, x2, y2 = boxes.T
    areas = (x2 - x1) * (y2 - y1)
    order = np.argsort(-scores, kind="stable")
    keep = []
    while order.size:
        i = order[0]
        keep.append(i)
        rest = order[1:]
        xx1 = np.maximum(x1[i], x1[rest]); yy1 = np.maximum(y1[i], y1[rest])
        xx2 = np.minimum(x2[i], x2[rest]); yy2 = np.minimum(y2[i], y2[rest])
        inter = np.clip(xx2 - xx1, 0, None) * np.clip(yy2 - yy1, 0, None)
        iou = inter / (areas[i] + areas[rest] - inter)
        order = rest[iou <= thr]
    return np.asarray(keep, np.int64)


def postprocess(pred: np.ndarray, conf_thre: float = 0.001, nms_thre: float = 0.65) -> np.ndarray:
    """-> [D, 7]: x1, y1, x2, y2, score(obj*cls), class index, (unused) ; class-aware NMS."""
    box = np.empty((pred.shape[0], 4), np.float32)
    box[:, 0] = pred[:, 0] - pred[:, 2] / 2
    box[:, 1] = pred[:, 1] - pred[:, 3] / 2
    box[:, 2] = pred[:, 0] + pred[:, 2] / 2
    box[:, 3] = pred[:, 1] + pred[:, 3] / 2
    cls_conf = pred[:, 5:].max(1)
    cls_pred = pred[:, 5:].argmax(1)
    score = pred[:, 4] * cls_conf
    m = score >= conf_thre
    box, score, cls_pred = box[m], score[m], cls_pred[m]
    keep = []
    for c in np.unique(cls_pred):
        idx = np.nonzero(cls_pred == c)[0]
        keep.append(idx[nms(box[idx], score[idx], nms_thre)])
    if not keep:
        return np.zeros((0, 6), np.float32)
    keep = np.concatenate(keep)
    keep = keep[np.argsort(-score[keep], kind="stable")]
    return np.concatenate([box[keep], score[keep, None], cls_pred[keep, None].astype(np.float32)], 1)


def to_coco(dets: np.ndarray, img_id: int, scale: float, class_ids: list[int]) -> list[dict]:
    out = []
    for x1, y1, x2, y2, s, c in dets:
        x1, y1, x2, y2 = x1 / scale, y1 / scale, x2 / scale, y2 / scale
        out.append({"image_id": int(img_id), "category_id": class_ids[int(c)],
                    "bbox": [float(x1), float(y1), float(x2 - x1), float(y2 - y1)], "score": float(s)})
    return out


def detect(levels, img_id: int, scale: float, class_ids: list[int]) -> list[dict]:
    return to_coco(postprocess(decode(levels)), img_id, scale, class_ids)
