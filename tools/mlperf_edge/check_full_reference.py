"""Evaluate this firmware's exported integer model on the host, independently of RTL timing."""

import argparse
import csv
import json
from pathlib import Path

import cv2
import numpy as np
from run_resnet_full import BUILD, MEANS, preprocess, receptive_fields


class IntegerReference:
    def __init__(self, directory):
        self.graph = json.loads((directory / "graph.json").read_text())
        params = (directory / "params.bin").read_bytes()
        self.layers = [dict(layer) for layer in self.graph["layers"]]
        sizes = {0: 3}
        for layer in self.layers:
            n = layer["shape"][2]
            if layer["op"] in ("Conv", "MatMul"):
                k = sizes[layer["src"]] * layer["kernel"] ** 2
                kp = (k + 7) & ~7
                groups = (n + 7) // 8
                stored = np.frombuffer(params, np.int8, groups * kp * 8, layer["weights"])
                layer["w"] = np.ascontiguousarray(
                    stored.reshape(groups, kp, 8)
                    .transpose(1, 0, 2)
                    .reshape(kp, groups * 8)[:k, :n],
                    dtype=np.float64,
                )
                for key, field in (("b", "bias"), ("q", "multiplier")):
                    layer[key] = np.frombuffer(params, "<i4", n, layer[field]).astype(np.int64)
            sizes[layer["offset"]] = n

    def run(self, rgb, capture=False):
        x = (
            np.rint((rgb.astype(np.float64) - MEANS) / self.graph["input_scale"])
            .clip(-127, 127)
            .astype(np.int8)
        )
        tensors = {0: x}
        for layer in self.layers:
            a = tensors[layer["src"]]
            kind = layer["op"]
            if kind in ("Conv", "MatMul"):
                h, w, n = layer["shape"]
                patches = receptive_fields(a, layer)
                accum = (patches.reshape(h * w, -1).astype(np.float64) @ layer["w"]).astype(
                    np.int64
                )
                y = (((accum + layer["b"]) * layer["q"] + (1 << 23)) >> 24).reshape(h, w, n)
            elif kind == "MaxPool":
                y = receptive_fields(a, layer, -127).max(axis=(2, 3))
            elif kind == "Add":
                y = (
                    a.astype(np.int32) * layer["src_mul"]
                    + tensors[layer["skip"]].astype(np.int32) * layer["skip_mul"]
                    + 32768
                ) >> 16
            elif kind == "ReduceMean":
                area = a.shape[0] * a.shape[1]
                y = ((a.sum(axis=(0, 1)) + area // 2) // area).reshape(layer["shape"])
            else:
                raise ValueError(kind)
            y = (
                y.astype("<i4")
                if kind == "MatMul"
                else y.clip(0 if layer["relu"] else -127, 127).astype(np.int8)
            )
            tensors[layer["offset"]] = y
        arena = None
        if capture:
            arena = bytearray(self.graph["arena_bytes"])
            for offset, tensor in tensors.items():
                arena[offset : offset + tensor.nbytes] = tensor.tobytes()
        return int(y.argmax()) - 1, arena


def read_rgb(path):
    x = preprocess(path)[0].transpose(1, 2, 0)
    return np.ascontiguousarray(np.rint(x + MEANS).astype(np.uint8))


def evaluate(directory, images, subset):
    model = IntegerReference(directory)
    rows = list(csv.DictReader(subset.open()))
    if set(model.graph["calibration"]) & {int(row["qsl_idx"]) for row in rows}:
        raise ValueError("Calibration and evaluation overlap")
    correct = matched = host_correct = 0
    cv2.setNumThreads(1)
    with (directory / "host_subset.csv").open("w", buffering=1) as f:
        writer = csv.writer(f)
        writer.writerow(["qsl_idx", "image", "label", "integer_host", "fp32"])
        for row in rows:
            capture = row["image"] == model.graph["image"]
            pred, arena = model.run(read_rgb(images / row["image"]), capture)
            if capture and arena != (directory / "golden.bin").read_bytes():
                raise RuntimeError(
                    "Exported integers and independent ONNX-based reference disagree"
                )
            label, fp = int(row["label"]), int(row["host_fp32"])
            correct += pred == label
            matched += pred == fp
            host_correct += fp == label
            writer.writerow([row["qsl_idx"], row["image"], label, pred, fp])
    result = dict(
        backend="host integer reference only",
        samples=len(rows),
        integer_correct=correct,
        fp32_correct=host_correct,
        top1_agree=matched,
    )
    print(result)
    (directory / "host_subset_summary.json").write_text(json.dumps(result, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model-dir", type=Path, required=True)
    parser.add_argument("--imagenet", type=Path, default=BUILD / "imagenet")
    parser.add_argument("--subset", type=Path, default=BUILD / "imagenet500/predictions.csv")
    args = parser.parse_args()
    evaluate(args.model_dir, args.imagenet, args.subset)
