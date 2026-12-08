"""Verify the frozen full-frame MediaPipe polygon frontend on the UBFC holdout."""

import argparse
from concurrent.futures import ProcessPoolExecutor
from contextlib import ExitStack
import csv
from functools import partial
from importlib.metadata import version
import json
from math import isfinite
from pathlib import Path
from time import perf_counter

import av
import cv2
from mediapipe.tasks import python as tasks
from mediapipe.tasks.python import vision

import compare_face_roi_frontends as frontend
from measure_mcd_landmark_development import INVALID_ROI, observations, sha256


LOCK_COMMIT = "fc5b0c75c2bfc0d73ee48802b777bee327fcea88"
LOCK_SHA256 = "1c68f857eb5acbe7675c697764141187353cb2cdc9843d0f4c216d604f65e34b"
SUBJECTS = tuple(f"subject{i}" for i in (4, 9, 12, 15, 18, 23, 26, 31, 34, 37, 40, 43, 46, 49))
CANDIDATE = "landmark_polygon"


def read_catalog(path):
    with path.open(encoding="utf-8-sig", newline="") as stream:
        rows = list(csv.DictReader(stream))
    if tuple(row["video_id"] for row in rows) != SUBJECTS:
        raise ValueError("The catalog must specify exactly the fixed fourteen independent IDs.")
    return rows


def native_frames(source, model, end_seconds, max_frames=None):
    """Yield original decoded frame rows with the established development clock."""
    cv2.setNumThreads(2)
    with ExitStack() as stack:
        video = stack.enter_context(av.open(str(source)))
        landmarker = stack.enter_context(vision.FaceLandmarker.create_from_options(
            vision.FaceLandmarkerOptions(base_options=tasks.BaseOptions(model_asset_path=str(model)),
                                         running_mode=vision.RunningMode.VIDEO, num_faces=2)))
        origin = None
        last_ms = -1
        count = 0
        for frame in video.decode(video=0):
            if frame.pts is None or frame.time_base is None or frame.time is None or (
                not isfinite(frame.time) or frame.is_corrupt or (frame.width, frame.height) != (640, 480)
            ):
                raise ValueError("Invalid native UBFC frame dimensions, presentation time, or decode status.")
            if origin is None:
                origin = frame.time
            time_s = frame.time - origin
            if time_s >= end_seconds:
                return
            stamp_ms = round(time_s * 1000)
            if stamp_ms <= last_ms:
                raise ValueError("Presentation times must increase at model clock resolution.")
            last_ms = stamp_ms
            count += 1
            rgb = frame.to_ndarray(format="rgb24")
            rows = {}
            for candidate, face, regions in observations(rgb, stamp_ms, landmarker):
                if face[7] == "invalid_landmarks":
                    face[7] = "missing"
                row = [count, f"{time_s:.9f}", frame.width, frame.height, *face]
                for region in regions:
                    row.extend(region if region is not None else INVALID_ROI)
                rows[candidate] = row
            yield rows, (count, frame.pts, frame.time_base.numerator, frame.time_base.denominator, f"{time_s:.17g}")
            if count == max_frames:
                return


def verify_fixture(source, model, expected_dir, output):
    candidates = ("landmark_rectangle", CANDIDATE)
    with ExitStack() as stack:
        readers = {}
        for candidate in candidates:
            stream = stack.enter_context((expected_dir / f"{candidate}.csv").open(newline="", encoding="utf-8"))
            readers[candidate] = csv.reader(stream)
            if tuple(next(readers[candidate])) != frontend.COLUMNS:
                raise ValueError("Development parity fixture uses the wrong CSV schema.")
        timing = frontend.COLUMNS.index("detector_ms")
        compared = 0
        frame_count = 60
        for rows, _ in native_frames(source, model, 30, max_frames=frame_count):
            for candidate in candidates:
                expected = next(readers[candidate])
                actual = [str(value) for value in rows[candidate]]
                if actual[:timing] + actual[timing+1:] != expected[:timing] + expected[timing+1:]:
                    raise ValueError(f"Frozen development parity failed for {candidate} frame {compared+1}.")
            compared += 1
        if compared != frame_count:
            raise ValueError("Development fixture has too few decoded frames.")
    result = f"subject1 first {compared} frames: rectangle and polygon rows exactly match except detector timing."
    (output / "development_parity.txt").write_text(result + "\n", encoding="utf-8")
    print(result, flush=True)


def extract_subject(record, root, model, output):
    subject = record["video_id"]
    source = root / subject / "vid.avi"
    start = perf_counter()
    rows_file = output / f"{subject}_{CANDIDATE}.csv"
    pts_file = output / f"{subject}_pts.csv"
    source_hash = ""
    count = observed = all_rois = ambiguous = 0
    try:
        if source.resolve().parent.parent != root or source.stat().st_size != int(record["bytes"]):
            raise ValueError("Unexpected PC14 archived source path or recorded file size.")
        source_hash = sha256(source)
        with (rows_file.with_suffix(".pending").open("x", encoding="utf-8", newline="") as rows_handle,
              pts_file.with_suffix(".pending").open("x", encoding="utf-8", newline="") as pts_handle):
            rows_writer, pts_writer = csv.writer(rows_handle), csv.writer(pts_handle)
            rows_writer.writerow(frontend.COLUMNS)
            pts_writer.writerow(("frame_index", "native_pts", "time_base_num", "time_base_den", "time_s"))
            for rows, pts in native_frames(source, model, 30):
                result = rows[CANDIDATE]
                rows_writer.writerow(result)
                pts_writer.writerow(pts)
                count += 1
                observed += result[4]
                ambiguous += result[11] == "ambiguous"
                all_rois += all(result[frontend.COLUMNS.index(f"{region}_valid")] for region in frontend.REGIONS)
            if not count:
                raise ValueError("No native frames decoded in the registered interval.")
        rows_file.with_suffix(".pending").replace(rows_file)
        pts_file.with_suffix(".pending").replace(pts_file)
        return (subject, CANDIDATE, rows_file.name, pts_file.name, source_hash, sha256(pts_file),
                count, observed, all_rois, ambiguous, perf_counter()-start, "ok")
    except (ValueError, OSError, RuntimeError) as issue:
        return (subject, CANDIDATE, "", "", source_hash, "", count, observed, all_rois, ambiguous,
                perf_counter()-start, f"{type(issue).__name__}: {issue}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("root", "catalog", "lock", "model", "fixture-video", "fixture-expected", "output"):
        parser.add_argument("--" + name, required=True, type=Path)
    parser.add_argument("--workers", type=int, default=2, choices=(1, 2, 3))
    args = parser.parse_args()
    if sha256(args.lock) != LOCK_SHA256:
        raise ValueError("The committed UBFC holdout lock does not match.")
    lock = json.loads(args.lock.read_text(encoding="utf-8"))
    if lock["candidate"] != CANDIDATE or tuple(lock["subjects"]) != SUBJECTS or (
        sha256(Path(frontend.__file__)) != lock["frontend_source_sha256"]
    ):
        raise ValueError("Registered lock, frontend source, or subject roster differs.")
    for package, expected in lock["python_packages"].items():
        if version(package) != expected:
            raise ValueError(f"{package}: expected exact lock version {expected}.")
    frontend.verify_model(args.model, "landmarker")
    if sha256(args.model) != lock["model_sha256"]:
        raise ValueError("Model checksum does not match the lock.")
    root = args.root.resolve()
    if root.name != "videos" or root.parent.name != "independent-cohort" or (
        root.parent.parent.name != "rppg-final-v1"
    ):
        raise ValueError("Use the archived PC14 independent original-video directory.")
    trials = read_catalog(args.catalog)
    output = args.output.resolve()
    output.mkdir()
    verify_fixture(args.fixture_video, args.model, args.fixture_expected, output)
    worker = partial(extract_subject, root=root, model=args.model, output=output)
    summary_columns = ("video_id", "candidate", "csv_path", "pts_path", "source_sha256", "pts_sha256",
                       "frames", "face_valid", "all_rois_valid", "ambiguous", "wall_s", "status")
    failures = 0
    with (output / "attempts.csv").open("x", encoding="utf-8", newline="") as index, (
        output / "provenance.csv"
    ).open("x", encoding="utf-8", newline="") as provenance, ProcessPoolExecutor(args.workers) as pool:
        attempts_writer, provenance_writer = csv.writer(index), csv.writer(provenance)
        attempts_writer.writerow(summary_columns[:3])
        provenance_writer.writerow(summary_columns)
        for row in pool.map(worker, trials):
            attempts_writer.writerow(row[:3])
            provenance_writer.writerow(row)
            index.flush()
            provenance.flush()
            print(f"{row[0]}: {row[6]} frames, {row[10]:.3f}s, {row[11]}", flush=True)
            failures += row[-1] != "ok"
    (output / "run.json").write_text(json.dumps({"lock_commit": LOCK_COMMIT, "lock_sha256": LOCK_SHA256,
                                                "frontend_sha256": lock["frontend_source_sha256"],
                                                "model_sha256": lock["model_sha256"],
                                                "packages": lock["python_packages"], "workers": args.workers}) + "\n",
                                     encoding="utf-8")
    return int(failures > 0)


if __name__ == "__main__":
    raise SystemExit(main())
