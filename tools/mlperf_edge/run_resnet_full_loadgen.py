"""SingleStream AccuracyOnly. Every query executes all of ResNet-50 on CPU/NPU RTL."""

import argparse
import array
import csv
import json
import shutil
from pathlib import Path

import cv2
import mlperf_loadgen as lg
from check_full_reference import IntegerReference, read_rgb
from run_resnet_full import BUILD, build, prepare, run


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--imagenet", type=Path, default=BUILD / "imagenet")
    parser.add_argument("--subset", type=Path, default=BUILD / "imagenet500/predictions.csv")
    parser.add_argument("--start", type=int, default=0)
    parser.add_argument("--count", type=int, default=1)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=False)
    with args.subset.open() as stream:
        rows = list(csv.DictReader(stream))
    if args.start < 0 or args.count < 1 or args.start + args.count > len(rows):
        parser.error("Sample range outside subset")
    rows = rows[args.start : args.start + args.count]
    val_map = (args.imagenet / "val_map.txt").read_text().splitlines()
    for row in rows:
        assert val_map[int(row["qsl_idx"])].split() == [row["image"], row["label"]]
    (out / "val_map.txt").write_text("".join(f"{r['image']} {r['label']}\n" for r in rows))
    firmware = out / "firmware"
    firmware.mkdir()
    metadata = prepare(firmware, args.imagenet, int(rows[0]["qsl_idx"]))
    if set(metadata["calibration"]) & {int(r["qsl_idx"]) for r in rows}:
        raise ValueError("Calibration overlaps the chosen subset")
    binary = build(firmware)
    reference = IntegerReference(firmware)
    scratch = out / "query"
    scratch.mkdir()
    loaded, errors, seen = {}, [], set()
    cv2.setNumThreads(1)

    def load(indices):
        try:
            for i in indices:
                loaded[i] = read_rgb(args.imagenet / rows[i]["image"])
        except Exception as exc:
            errors.append(exc)

    def unload(indices):
        for i in indices:
            loaded.pop(i, None)

    with (out / "measured.csv").open("w", buffering=1) as stream:
        writer = csv.writer(stream)
        writer.writerow(["qsl_idx", "original_idx", "image", "label", "rtl", "fp32", "cycles"])

        def issue(samples):
            for sample in samples:
                prediction = -1
                if not errors:
                    try:
                        i = sample.index
                        row = rows[i]
                        rgb = loaded[i]
                        rgb.tofile(scratch / "image.rgb")
                        ref_class, golden = reference.run(rgb, capture=True)
                        (scratch / "golden.bin").write_bytes(golden)
                        data = dict(
                            metadata,
                            image=row["image"],
                            label=int(row["label"]),
                            fp32=int(row["host_fp32"]),
                            int_reference=ref_class,
                        )
                        result = run(scratch, data, binary, firmware)
                        prediction = result["top1"]
                        if i not in seen:
                            writer.writerow(
                                [
                                    i,
                                    row["qsl_idx"],
                                    row["image"],
                                    row["label"],
                                    prediction,
                                    row["host_fp32"],
                                    result["cycles"],
                                ]
                            )
                            seen.add(i)
                            shutil.copyfile(scratch / "result.json", out / f"sample-{i}.json")
                    except Exception as exc:
                        errors.append(exc)
                payload = array.array("i", [prediction])
                lg.QuerySamplesComplete(
                    [lg.QuerySampleResponse(sample.id, payload.buffer_info()[0], payload.itemsize)]
                )

        settings = lg.TestSettings()
        settings.scenario = lg.TestScenario.SingleStream
        settings.mode = lg.TestMode.AccuracyOnly
        logs = lg.LogSettings()
        logs.log_output.outdir = str(out)
        sut = lg.ConstructSUT(issue, lambda: None)
        qsl = lg.ConstructQSL(len(rows), min(len(rows), 32), load, unload)
        try:
            lg.StartTestWithLogSettings(sut, qsl, settings, logs)
        finally:
            lg.DestroyQSL(qsl)
            lg.DestroySUT(sut)
    if errors:
        raise errors[0]
    if len(seen) != len(rows):
        raise RuntimeError("Missing RTL responses")
    measured = list(csv.DictReader((out / "measured.csv").open()))
    correct = sum(int(r["rtl"]) == int(r["label"]) for r in measured)
    (out / "summary.json").write_text(
        json.dumps({"samples": len(rows), "rtl_top1_correct": correct}, indent=2)
    )


if __name__ == "__main__":
    main()
