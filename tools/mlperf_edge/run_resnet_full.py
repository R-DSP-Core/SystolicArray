"""Run a complete 224x224 ResNet-50 on the CPU/NPU RTL and compare every layer."""

import argparse
import hashlib
import json
import re
import subprocess
import time
from pathlib import Path

import numpy as np
import onnx
import onnxruntime as ort
from onnx import helper, numpy_helper, TensorProto
from run_resnet_fc import BUILD, ROOT, preprocess

MEANS = np.array([123.68, 116.78, 103.94], dtype=np.float32)
OPS = ["Conv", "MaxPool", "Add", "ReduceMean", "MatMul"]


def load_graph():
    path = BUILD / "resnet50_v1.onnx"
    if hashlib.md5(path.read_bytes()).hexdigest() != "f6a4da60cd5f084d97efc2c1ddb10beb":
        raise ValueError("Unexpected ONNX model")
    model = onnx.load(path)
    weights = {i.name: numpy_helper.to_array(i) for i in model.graph.initializer}
    consumers = {}
    for node in model.graph.node:
        for name in node.input:
            consumers.setdefault(name, []).append(node)
    alias = {}
    ops = []
    for n in model.graph.node:
        if n.op_type == "Squeeze":
            alias[n.output[0]] = n.input[0]
            continue
        if n.op_type in ("Softmax", "ArgMax", "Relu") or (
            n.op_type == "Add" and n.input[1] in weights
        ):
            continue
        if n.op_type not in OPS:
            raise ValueError(n.op_type)
        end = n.output[0]
        followers = consumers[end]
        relu = len(followers) == 1 and followers[0].op_type == "Relu"
        if relu or n.op_type == "MatMul":
            end = followers[0].output[0]
        attrs = {a.name: helper.get_attribute_value(a) for a in n.attribute}
        if n.op_type in ("Conv", "MaxPool"):
            attrs.setdefault("pads", [0, 0, 0, 0])
            assert attrs["kernel_shape"][0] == attrs["kernel_shape"][1]
            assert attrs["strides"][0] == attrs["strides"][1]
            assert attrs["pads"][0] == attrs["pads"][1] and attrs["pads"][2] == attrs["pads"][3]
            assert attrs.get("dilations", [1, 1]) == [1, 1] and attrs.get("group", 1) == 1
        ops.append(
            dict(
                kind=n.op_type,
                src=alias.get(n.input[0], n.input[0]),
                name=end,
                other=n.input[1] if n.op_type == "Add" else None,
                weight=n.input[1] if n.op_type in ("Conv", "MatMul") else None,
                bias=(
                    n.input[2]
                    if n.op_type == "Conv"
                    else followers[0].input[1]
                    if n.op_type == "MatMul"
                    else None
                ),
                relu=relu,
                kernel=attrs.get("kernel_shape", [1])[0],
                stride=attrs.get("strides", [1])[0],
                pad=attrs.get("pads", [0])[0],
                after=attrs.get("pads", [0, 0, 0, 0])[2],
            )
        )
    assert [sum(o["kind"] == k for o in ops) for k in OPS] == [53, 1, 16, 1, 1]
    inp = model.graph.input[0].name
    for o in ops:
        model.graph.output.append(helper.make_tensor_value_info(o["name"], TensorProto.FLOAT, None))
    opts = ort.SessionOptions()
    opts.intra_op_num_threads = 4
    return (
        inp,
        ops,
        weights,
        ort.InferenceSession(model.SerializeToString(), opts, providers=["CPUExecutionProvider"]),
    )


def receptive_fields(x, o, fill=0):
    pad, after, k, stride = (o[s] for s in ("pad", "after", "kernel", "stride"))
    padded = np.pad(x, ((pad, after), (pad, after), (0, 0)), constant_values=fill)
    v = np.lib.stride_tricks.sliding_window_view(padded, (k, k), axis=(0, 1))
    return v[::stride, ::stride].transpose(0, 1, 3, 4, 2)


def prepare(out, dataset, sample):
    inp, ops, weights, session = load_graph()
    val = [
        (f, int(y))
        for f, y in (s.split() for s in (dataset / "val_map.txt").read_text().splitlines())
    ]
    if not 0 <= sample < len(val):
        raise ValueError("Image index outside val_map")
    # 独立的工程校准样本；禁止评测图片参与选尺度。非正式MLPerf校准协议。
    calibration = [i for i in range(len(val) - 1, -1, -1) if i != sample][:8]
    ranges = {}
    for i in calibration:
        vals = session.run([o["name"] for o in ops], {inp: preprocess(dataset / val[i][0])})
        for o, t in zip(ops, vals):
            ranges[o["name"]] = max(ranges.get(o["name"], 0), float(np.max(np.abs(t))))
        del vals
    image = preprocess(dataset / val[sample][0])
    ref_fp = int(session.run(["ArgMax:0"], {inp: image})[0].item()) - 1
    rgb = np.rint(image[0].transpose(1, 2, 0) + MEANS).astype(np.uint8)
    rgb.tofile(out / "image.rgb")
    xs = float(np.max(np.maximum(MEANS, 255 - MEANS))) / 127
    lut = np.rint((np.arange(256)[None, :] - MEANS[:, None]) / xs).clip(-127, 127).astype(np.int8)
    arr = lut[np.arange(3), rgb]
    arrays = {inp: arr}
    offsets = {inp: 0}
    scales = {inp: xs}
    arena = bytearray(arr.tobytes())
    blob = bytearray()

    def append(storage, data):
        storage.extend(bytes((-len(storage)) % 8))
        offset = len(storage)
        storage.extend(np.ascontiguousarray(data).tobytes())
        return offset

    rows = []
    details = []
    for i, o in enumerate(ops):
        kind, src, name = o["kind"], o["src"], o["name"]
        x = arrays[src]
        h, _, c = x.shape
        sx = scales[src]
        sy = max(ranges[name], 1e-8) / 127
        wo = bo = mo = am = bm = skip = 0
        mac = 0
        if kind in ("Conv", "MatMul"):
            w = weights[o["weight"]]
            if kind == "MatMul":
                sy = 1 / 256  # 将分类logit保留为INT32 Q8，再取argmax。
            else:
                w = w.transpose(2, 3, 1, 0)
            n = w.shape[-1]
            w = w.reshape(-1, n)
            sw = np.maximum(np.max(abs(w), axis=0).astype(np.float64) / 127, 1e-12)
            qw = np.rint(w / sw).clip(-127, 127).astype(np.int8)
            qbias = np.rint(weights[o["bias"]] / (sx * sw)).astype(np.int64)
            # 常数输出通道的近零权重不应迫使偏置溢出INT32。
            min_scale = np.abs(weights[o["bias"]]) / (sx * (1 << 29))
            if np.any(sw < min_scale):
                sw = np.maximum(sw, min_scale)
                qw = np.rint(w / sw).clip(-127, 127).astype(np.int8)
                qbias = np.rint(weights[o["bias"]] / (sx * sw)).astype(np.int64)
            mult = np.rint(sx * sw / sy * (1 << 24)).astype(np.int64)
            assert max(abs(qbias)) < 2**30 and max(abs(mult)) < 2**31
            padded = np.pad(qw, ((0, (-len(qw)) % 8), (0, (-n) % 8)))
            wo = append(blob, padded.reshape(len(padded), -1, 8).transpose(1, 0, 2))
            bo = append(blob, qbias.astype("<i4"))
            mo = append(blob, mult.astype("<i4"))
            patches = receptive_fields(x, o)
            oh = patches.shape[0]
            # FP64 sums of integer products are exact at these K dimensions.
            accum = (
                patches.reshape(oh * oh, -1).astype(np.float64) @ qw.astype(np.float64)
            ).astype(np.int64)
            assert np.max(abs(accum + qbias)) < 2**31
            y = (((accum + qbias) * mult + (1 << 23)) >> 24).reshape(oh, oh, n)
            mac = y.size * len(qw)
        elif kind == "MaxPool":
            sy = sx
            y = receptive_fields(x, o, -127).max(axis=(2, 3))
        elif kind == "ReduceMean":
            sy = sx
            y = ((x.sum(axis=(0, 1)) + h * h // 2) // (h * h)).reshape(1, 1, c)
        else:
            skip = offsets[o["other"]]
            am = int(round(sx / sy * 65536))
            bm = int(round(scales[o["other"]] / sy * 65536))
            assert 127 * (am + bm) + 32768 < 2**31
            y = (x.astype(np.int32) * am + arrays[o["other"]].astype(np.int32) * bm + 32768) >> 16
        y = (
            y.astype("<i4")
            if kind == "MatMul"
            else y.clip(0 if o["relu"] else -127, 127).astype(np.int8)
        )
        oh, ow, n = y.shape
        assert oh == ow
        dst = append(arena, y)
        offsets[name] = dst
        scales[name] = sy
        arrays[name] = y
        rows.append(
            [
                OPS.index(kind),
                offsets[src],
                skip,
                dst,
                h,
                c,
                ow,
                n,
                o["kernel"],
                o["stride"],
                o["pad"],
                int(o["relu"]),
                wo,
                bo,
                mo,
                bm,
                am,
            ]
        )
        details.append(
            dict(
                node=name,
                op=kind,
                shape=list(y.shape),
                offset=dst,
                bytes=y.nbytes,
                macs=mac,
                src=offsets[src],
                skip=skip,
                relu=o["relu"],
                kernel=o["kernel"],
                stride=o["stride"],
                pad=o["pad"],
                after=o["after"],
                weights=wo,
                bias=bo,
                multiplier=mo,
                src_mul=am,
                skip_mul=bm,
            )
        )
    (out / "golden.bin").write_bytes(arena)
    (out / "params.bin").write_bytes(blob)
    with (out / "resnet_graph.h").open("w") as f:
        f.write("static const int8_t input_lut[3][256]={\n")
        for row in lut:
            f.write("{" + ",".join(map(str, row)) + "},\n")
        f.write("};\nstatic const Layer layers[]={\n")
        for row in rows:
            f.write("{" + ",".join(map(str, row)) + "},\n")
        f.write(f"}};\n#define LOGITS_OFFSET {dst}u\n")
    # Activations start empty in simulated RAM. Only image bytes and model constants enter RTL.
    (out / "model.S").write_text(
        f'.section .model_weights,"a"\n.balign 8\n.global model_bytes\nmodel_bytes:\n.incbin "{out}/params.bin"\n.balign 8\n.global rgb_input\nrgb_input:\n.zero {rgb.size}\n.section .tensor_workspace,"aw",@progbits\n.balign 8\n.global arena\narena:\n.zero {len(arena)}\n'
    )
    data = dict(
        image=val[sample][0],
        index=sample,
        label=val[sample][1],
        fp32=ref_fp,
        int_reference=int(y.argmax()) - 1,
        calibration=calibration,
        arena_bytes=len(arena),
        input_bytes=rgb.size,
        input_scale=xs,
        layers=details,
        macs=sum(d["macs"] for d in details),
    )
    (out / "graph.json").write_text(json.dumps(data, indent=2))
    return data


def build(out):
    subprocess.run(
        [
            "clang",
            "--target=riscv32-unknown-elf",
            "-march=rv32im_zicsr",
            "-mabi=ilp32",
            "-c",
            out / "model.S",
            "-o",
            out / "model.o",
        ],
        check=True,
    )
    binary = out / "bin/resnet_full.bin"
    subprocess.run(
        [
            "make",
            "-B",
            "-C",
            ROOT / "test_program",
            str(binary),
            "PROGRAM=resnet_full",
            "SUPPORTED_PROGRAMS=resnet_full",
            f"PROGRAM_SOURCE={ROOT}/tools/mlperf_edge/resnet_full.c",
            f"WORK_DIR={out}",
            f"BIN_DIR={out}/bin",
            "LINK_SCRIPT=src/link_mlperf.ld",
            f"EXTRA_CPPFLAGS=-DTB_QUIET_PERF=1 -I{out}",
            "OBJECTS="
            + " ".join(str(out / (s + ".o")) for s in ("crt0", "runtime", "resnet_full", "model")),
        ],
        check=True,
    )
    return binary


def run(out, data, binary, firmware_dir=None):
    firmware_dir = out if firmware_dir is None else firmware_dir
    symbols = subprocess.check_output(
        ["llvm-nm", "--defined-only", firmware_dir / "resnet_full.elf"], text=True
    )
    addr = {l.split()[-1]: int(l.split()[0], 16) for l in symbols.splitlines()}
    assert addr["arena"] + data["arena_bytes"] <= 128 * 1024**2
    wall_start = time.monotonic()
    with (out / "rtl.log").open("w") as log:
        subprocess.run(
            [
                BUILD / "sim/Vcv32e40x_verilator_top",
                f"+firmware_bin={binary}",
                "+memory_mib=128",
                f"+input_bin={out}/image.rgb",
                f"+input_addr={addr['rgb_input']}",
                "+timeout_cycles=10000000000",
                f"+memory_dump={out}/actual.bin",
                f"+dump_offset={addr['arena']}",
                f"+dump_bytes={data['arena_bytes']}",
            ],
            stdout=log,
            stderr=subprocess.STDOUT,
            check=True,
        )
    (out / "simulation_seconds.txt").write_text(str(time.monotonic() - wall_start))
    return verify(out, data)


def verify(out, data):
    actual = (out / "actual.bin").read_bytes()
    golden = (out / "golden.bin").read_bytes()
    assert len(actual) == len(golden)
    if actual[: data["input_bytes"]] != golden[: data["input_bytes"]]:
        raise ValueError("CPU RGB input quantization differs from reference")
    for l in data["layers"]:
        i = l["offset"]
        j = i + l["bytes"]
        if actual[i:j] != golden[i:j]:
            av = np.frombuffer(actual[i:j], dtype="<i4" if l["op"] == "MatMul" else np.int8)
            ev = np.frombuffer(golden[i:j], dtype=av.dtype)
            at = int(np.flatnonzero(av != ev)[0])
            raise RuntimeError(f"Layer {l['node']}, element {at}: RTL={av[at]}, reference={ev[at]}")
    log = (out / "rtl.log").read_text()
    layers = list(map(int, re.findall(r"Layer cycles:\s*(\d+)", log)))
    assert len(layers) == len(data["layers"])
    cycles = (int(re.search(r"Network cycles hi:\s*(\d+)", log)[1]) << 32) + (
        int(re.search(r"Network cycles lo:\s*(-?\d+)", log)[1]) & 0xFFFFFFFF
    )
    pred = int(re.search(r"ImageNet class:\s*(-?\d+)", log)[1])
    assert pred == data["int_reference"] and "AXI DMA CHECKER PASS" in log
    result = dict(
        image=data["image"],
        label=data["label"],
        top1=pred,
        fp32=data["fp32"],
        cycles=cycles,
        layer_cycles=layers,
        all_layer_outputs_exact=True,
        macs=data["macs"],
    )
    wall_path = out / "simulation_seconds.txt"
    if wall_path.exists():
        result["simulation_wall_seconds"] = float(wall_path.read_text())
    (out / "result.json").write_text(json.dumps(result, indent=2))
    print(result, flush=True)
    return result


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--imagenet", type=Path, default=BUILD / "imagenet")
    p.add_argument("--index", type=int, default=19498)
    p.add_argument("--verify-only", action="store_true", help="verify completed RTL RAM dump")
    p.add_argument("--prepare-only", action="store_true")
    p.add_argument("--output", type=Path, default=BUILD / "full_resnet_19498")
    args = p.parse_args()
    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=True)
    if args.verify_only:
        verify(out, json.loads((out / "graph.json").read_text()))
        raise SystemExit(0)
    data = prepare(out, args.imagenet, args.index)
    print(f"Prepared {len(data['layers'])} stages, {data['macs']} MACs.", flush=True)
    if not args.prepare_only:
        run(out, data, build(out))
