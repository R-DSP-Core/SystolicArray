"""LoadGen SingleStream accuracy for a host ResNet-50 backbone and RTL classifier."""
import argparse
import array
import csv
import hashlib
import re
import subprocess
from pathlib import Path

import mlperf_loadgen as lg
import numpy as np
import onnx
import onnxruntime as ort
from onnx import TensorProto, helper, numpy_helper

ROOT = Path(__file__).resolve().parents[2]
BUILD = ROOT / "build/mlperf_edge"


def preprocess(path):
    import cv2

    image = cv2.imread(str(path), cv2.IMREAD_COLOR)
    if image is None:
        raise ValueError(f"Unreadable image: {path}")
    image = cv2.cvtColor(image, cv2.COLOR_BGR2RGB)
    h, w = image.shape[:2]
    size = (256, int(256*h/w)) if h > w else (int(256*w/h), 256)
    image = cv2.resize(image, size, interpolation=cv2.INTER_AREA)
    x, y = (size[0]-224)//2, (size[1]-224)//2
    crop = image[y:y+224, x:x+224].astype(np.float32)
    crop -= np.array([123.68, 116.78, 103.94], dtype=np.float32)
    return np.ascontiguousarray(crop.transpose(2, 0, 1)[None])


class Classifier:
    def __init__(self, directory):
        self.directory = directory
        model = BUILD / "resnet50_v1.onnx"
        if hashlib.md5(model.read_bytes()).hexdigest() != "f6a4da60cd5f084d97efc2c1ddb10beb":
            raise ValueError("Unexpected ResNet-50 ONNX checksum")
        graph = onnx.load(model)
        tensors = {i.name: i for i in graph.graph.initializer}
        fc = next(n for n in graph.graph.node if n.op_type == "MatMul")
        self.feature = fc.input[0]
        w = numpy_helper.to_array(tensors[fc.input[1]])
        self.bias = numpy_helper.to_array(tensors["resnet_model/dense/bias/read:0"])
        self.ws = np.maximum(np.max(abs(w), axis=0)/127, 1e-12)
        weights = np.rint(w/self.ws).astype(np.int8)
        self.int_weights = weights.astype(np.int32)
        packed = np.pad(weights, ((0, 0), (0, 7))).reshape(8, 256, 126, 8).transpose(0, 2, 1, 3)
        graph.graph.output.append(helper.make_tensor_value_info(self.feature, TensorProto.FLOAT, [1, 2048]))
        opts = ort.SessionOptions()
        opts.intra_op_num_threads = 4
        self.session = ort.InferenceSession(graph.SerializeToString(), opts, providers=["CPUExecutionProvider"])
        self.input_name = self.session.get_inputs()[0].name
        packed.tofile(directory/"fc_weights.bin")
        (directory/"resnet_fc_data.h").write_text(
            'extern const int8_t weights[2064384], features[2048];\n'
            f'#define FIRST_WEIGHT ({int(packed.flat[0])})\n#define LAST_WEIGHT ({int(packed.flat[-1])})\n')
        blob = directory/"fc_blob.S"
        blob.write_text('.section .model_weights,"a"\n.balign 8\n.globl weights\nweights:\n'
                        f'.incbin "{directory}/fc_weights.bin"\n.globl features\nfeatures:\n.zero 2048\n')
        subprocess.run(["clang", "--target=riscv32-unknown-elf", "-march=rv32im_zicsr", "-mabi=ilp32",
                        "-c", blob, "-o", directory/"blob.o"], check=True)
        objects = " ".join(str(directory/(s+".o")) for s in ("crt0", "runtime", "resnet_fc", "blob"))
        subprocess.run(["make", "-B", "-C", ROOT/"test_program", str(directory/"bin/resnet_fc.bin"), "PROGRAM=resnet_fc",
                        "SUPPORTED_PROGRAMS=resnet_fc", f"PROGRAM_SOURCE={ROOT}/tools/mlperf_edge/resnet_fc.c",
                        f"WORK_DIR={directory}", f"BIN_DIR={directory}/bin", "LINK_SCRIPT=src/link_mlperf.ld",
                        f"EXTRA_CPPFLAGS=-DTB_QUIET_PERF=1 -I{directory}", f"OBJECTS={objects}"], check=True)
        symbols = subprocess.check_output(["llvm-nm", "--defined-only", directory/"resnet_fc.elf"], text=True)
        addr = {s.split()[-1]: int(s.split()[0], 16) for s in symbols.splitlines()}
        self.input_addr, self.output_addr = addr["features"], addr["tile_c"]

    def run(self, image):
        reference, x = self.session.run(["ArgMax:0", self.feature], {self.input_name: image})
        xs = max(float(np.max(abs(x)))/127, 1e-12)
        a = np.rint(x.flatten()/xs).astype(np.int8)
        d = self.directory
        a.tofile(d/"input.bin")
        log = subprocess.run([BUILD/"sim/Vcv32e40x_verilator_top", "+memory_mib=128",
                              f"+firmware_bin={d}/bin/resnet_fc.bin", f"+input_bin={d}/input.bin",
                              f"+input_addr={self.input_addr}", "+timeout_cycles=5000000",
                              f"+memory_dump={d}/output.bin", f"+dump_offset={self.output_addr}",
                              "+dump_bytes=4004"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        (d/"fc_rtl.log").write_text(log.stdout)
        log.check_returncode()
        actual = np.fromfile(d/"output.bin", dtype="<i4")
        np.testing.assert_array_equal(actual, a.astype(np.int32) @ self.int_weights)
        cycles = int(re.search(r"Classifier cycles: (\d+)", log.stdout)[1])
        return int(np.argmax(actual*xs*self.ws+self.bias)), int(reference.item()), cycles


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--imagenet", type=Path, help="JPEG directory containing val_map.txt")
    group.add_argument("--input-npy", type=Path)
    parser.add_argument("--count", type=int, help="first N entries of val_map.txt (default: all)")
    parser.add_argument("--output", type=Path, default=BUILD/"fc_loadgen")
    args = parser.parse_args()
    d = args.output.resolve()
    d.mkdir(parents=True, exist_ok=True)
    rows = [(None, None)]
    if args.imagenet:
        import cv2
        cv2.setNumThreads(1)
        rows = [(name, int(label)) for name, label in
                (line.split() for line in (args.imagenet/"val_map.txt").read_text().splitlines())]
    if args.count is not None:
        if not 0 < args.count <= len(rows):
            parser.error("--count outside dataset")
        rows = rows[:args.count]
    classifier = Classifier(d)
    loaded, seen, errors = {}, set(), []
    correct = reference_correct = agreement = 0

    def load(indices):
        try:
            for i in indices:
                if args.imagenet:
                    image = preprocess(args.imagenet/rows[i][0])
                elif args.input_npy:
                    image = np.load(args.input_npy, allow_pickle=False)
                else:
                    image = np.random.default_rng(2026).uniform(-128, 127, (1,3,224,224)).astype(np.float32)
                if image.shape != (1,3,224,224) or image.dtype != np.float32:
                    raise ValueError("Expected preprocessed FP32 [1,3,224,224]")
                loaded[i] = image
        except Exception as exc:
            errors.append(exc)

    def unload(indices):
        for i in indices:
            loaded.pop(i, None)

    with (d/"predictions.csv").open("w", buffering=1) as report:
        writer = csv.writer(report)
        writer.writerow(["qsl_idx","image","label","rtl_hybrid","host_fp32","classifier_cycles"])
        def issue(samples):
            nonlocal correct, reference_correct, agreement
            for sample in samples:
                prediction = -1
                if not errors:
                    try:
                        i = sample.index
                        raw, reference, cycles = classifier.run(loaded[i])
                        # ONNX index 0 is background; ImageNet val_map is zero-based.
                        prediction = raw-1 if args.imagenet else raw
                        reference -= int(bool(args.imagenet))
                        if i not in seen:
                            name, label = rows[i]
                            writer.writerow([i, name, label, prediction, reference, cycles])
                            correct += prediction == label
                            reference_correct += reference == label
                            agreement += prediction == reference
                            seen.add(i)
                    except Exception as exc:
                        errors.append(exc)
                payload = array.array("i", [prediction])
                lg.QuerySamplesComplete([lg.QuerySampleResponse(sample.id, payload.buffer_info()[0], payload.itemsize)])

        settings = lg.TestSettings()
        settings.scenario = lg.TestScenario.SingleStream
        settings.mode = lg.TestMode.AccuracyOnly
        logs = lg.LogSettings()
        logs.log_output.outdir = str(d)
        sut = lg.ConstructSUT(issue, lambda: None)
        qsl = lg.ConstructQSL(len(rows), min(64, len(rows)), load, unload)
        try:
            lg.StartTestWithLogSettings(sut, qsl, settings, logs)
        finally:
            lg.DestroyQSL(qsl)
            lg.DestroySUT(sut)
    if errors:
        raise errors[0]
    if len(seen) != len(rows):
        raise RuntimeError(f"Only {len(seen)}/{len(rows)} unique responses")
    print(f"Verified all 1001 integer accumulators per image. FP32/hybrid agreement {agreement}/{len(rows)}")
    if args.imagenet:
        print(f"ImageNet top-1: hybrid {correct}/{len(rows)}, FP32 {reference_correct}/{len(rows)}")
    else:
        print((d/"predictions.csv").read_text())


if __name__ == "__main__":
    main()
