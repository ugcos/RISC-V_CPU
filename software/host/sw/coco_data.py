"""COCO val2017 access, YOLOX-identical letterbox, splits and AP evaluation.

Images are read with cv2.imdecode(np.fromfile(...)) (Chinese path safe).  The
letterbox reproduces YOLOX exactly: COCODataset.load_resized_img followed by
data_augment.preproc (two INTER_LINEAR resizes, pad 114, top-left, BGR uint8).
"""
from __future__ import annotations

import contextlib
import io
import json
import os
from pathlib import Path

import cv2
import numpy as np

V5 = Path(__file__).resolve().parents[1]
COCO_DIR = V5.parent / "YOLOX" / "YOLOX-main" / "datasets" / "COCO"
ANN = COCO_DIR / "annotations" / "instances_val2017.json"
IMG_DIR = COCO_DIR / "val2017"
CACHE = V5 / "cache"
CALIB_SEED = 20261021
N_CALIB = 500

_coco = None


def coco():
    global _coco
    if _coco is None:
        from pycocotools.coco import COCO
        with contextlib.redirect_stdout(io.StringIO()):
            _coco = COCO(str(ANN))
    return _coco


def image_ids() -> list[int]:
    return sorted(coco().getImgIds())


def class_ids() -> list[int]:
    return sorted(coco().getCatIds())


def file_name(img_id: int) -> str:
    return coco().loadImgs(img_id)[0]["file_name"]


def read_bgr(img_id: int) -> np.ndarray:
    img = cv2.imdecode(np.fromfile(str(IMG_DIR / file_name(img_id)), np.uint8), cv2.IMREAD_COLOR)
    assert img is not None, img_id
    return img


def letterbox(img: np.ndarray, size: int) -> np.ndarray:
    """uint8 HWC BGR size x size, identical to YOLOX val path."""
    r = min(size / img.shape[0], size / img.shape[1])
    img = cv2.resize(img, (int(img.shape[1] * r), int(img.shape[0] * r)),
                     interpolation=cv2.INTER_LINEAR).astype(np.uint8)
    r = min(size / img.shape[0], size / img.shape[1])
    out = np.full((size, size, 3), 114, np.uint8)
    res = cv2.resize(img, (int(img.shape[1] * r), int(img.shape[0] * r)),
                     interpolation=cv2.INTER_LINEAR).astype(np.uint8)
    out[: res.shape[0], : res.shape[1]] = res
    return out


def scale_of(img_id: int, size: int) -> float:
    info = coco().loadImgs(img_id)[0]
    return min(size / float(info["height"]), size / float(info["width"]))


def splits() -> dict:
    ids = image_ids()
    pick = np.random.default_rng(CALIB_SEED).choice(len(ids), N_CALIB, replace=False)
    calib = sorted(ids[i] for i in pick)
    cs = set(calib)
    return {"calib": calib, "eval4500": [i for i in ids if i not in cs], "all": ids}


def write_calib_list(path: Path) -> None:
    s = splits()
    path.write_text(json.dumps({"seed": CALIB_SEED, "method": "np.random.default_rng(seed).choice(5000,500,replace=False) over image_ids sorted ascending",
                                "count": len(s["calib"]), "image_ids": s["calib"],
                                "file_names": [file_name(i) for i in s["calib"]]}, indent=1), encoding="utf-8")


def _build_one(args):
    img_id, size = args
    return letterbox(read_bgr(img_id), size)


def cached_images(size: int) -> tuple[np.ndarray, list[int]]:
    """memmap uint8 [5000, size, size, 3] in image_ids() order (regenerable cache)."""
    ids = image_ids()
    CACHE.mkdir(exist_ok=True)
    path = CACHE / f"val2017_letterbox_{size}.u8"
    done = CACHE / f"val2017_letterbox_{size}.done"
    if not done.exists():
        from concurrent.futures import ThreadPoolExecutor
        mm = np.memmap(path, np.uint8, "w+", shape=(len(ids), size, size, 3))
        with ThreadPoolExecutor(8) as ex:
            for i, im in enumerate(ex.map(_build_one, [(i, size) for i in ids], chunksize=16)):
                mm[i] = im
        mm.flush()
        del mm
        done.write_text("ok")
    return np.memmap(path, np.uint8, "r", shape=(len(ids), size, size, 3)), ids


def coco_eval(dets: list[dict], img_ids: list[int]) -> list[float]:
    """Standard pycocotools COCOeval bbox on the given image subset; returns 12 stats."""
    from pycocotools.cocoeval import COCOeval
    gt = coco()
    dets = [d for d in dets if d["image_id"] in set(img_ids)]
    if not dets:
        return [0.0] * 12
    with contextlib.redirect_stdout(io.StringIO()):
        dt = gt.loadRes(dets)
        ev = COCOeval(gt, dt, "bbox")
        ev.params.imgIds = list(img_ids)
        ev.evaluate()
        ev.accumulate()
        ev.summarize()
    return [float(x) for x in ev.stats]


def coco_eval_two(det_arr: np.ndarray, all_ids: list[int], sub_ids: list[int]) -> tuple[list[float], list[float]]:
    """One COCOeval.evaluate on all_ids, accumulate/summarize on all_ids and on the sub_ids subset.

    det_arr: [N,7] float64 rows (image_id, x, y, w, h, score, category_id).
    Equivalent to two independent evaluations (per-image matching does not depend on the image set).
    """
    import copy
    from pycocotools.cocoeval import COCOeval
    gt = coco()
    with contextlib.redirect_stdout(io.StringIO()):
        dt = gt.loadRes(det_arr)
        ev = COCOeval(gt, dt, "bbox")
        ev.params.imgIds = list(all_ids)
        ev.evaluate()
        full_eval, full_pe = ev.evalImgs, copy.deepcopy(ev._paramsEval)
        ev.accumulate()
        ev.summarize()
        st_all = [float(x) for x in ev.stats]
        I0, A0 = len(full_pe.imgIds), len(full_pe.areaRng)
        pos = {i: n for n, i in enumerate(full_pe.imgIds)}
        keep = [pos[i] for i in sub_ids]
        sub = []
        for k in range(len(full_pe.catIds)):
            for a in range(A0):
                base = k * A0 * I0 + a * I0
                sub.extend(full_eval[base + i] for i in keep)
        ev.evalImgs = sub
        ev._paramsEval.imgIds = list(sub_ids)
        ev.params.imgIds = list(sub_ids)
        ev.accumulate()
        ev.summarize()
        st_sub = [float(x) for x in ev.stats]
    return st_all, st_sub


def dets_to_array(dets: list[dict]) -> np.ndarray:
    return np.array([[d["image_id"], *d["bbox"], d["score"], d["category_id"]] for d in dets], np.float64).reshape(-1, 7)
