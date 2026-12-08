"""Export landmark RGB for the six registered public recovery development videos."""

import argparse
from contextlib import ExitStack
import csv
from hashlib import file_digest
from importlib.metadata import version
from math import isfinite
from pathlib import Path
from time import perf_counter

import av
import cv2
import mediapipe as mp
from mediapipe.tasks import python as tasks
from mediapipe.tasks.python import vision
import numpy as np

from compare_face_roi_frontends import (
    COLUMNS, LANDMARK_GROUPS, MODEL_SPECS, contour_roi, face_record, timed, verify_model,
)


SUBJECTS = ("1107", "1113", "1115", "1149", "1156", "1176")
REVISION = "bf59b3cd1414c2a510d83c3125f16bb87d469ebb"
MANIFEST_SHA256 = "2ff6aa1dcf412d3df793549ec4d0523954bcfea810a2dc8fd85039888d3f8bc9"
OUTPUT_CANDIDATES = ("landmark_rectangle", "landmark_polygon")
INVALID_ROI = ("", "", "", 0, 0, "", "", "", "", "")
END_SECONDS = 60
PTS_TOLERANCE_SECONDS = 1e-9
FRAME_SIZE = (640, 480)


def sha256(path):
    with path.open("rb") as stream:
        return file_digest(stream, "sha256").hexdigest()


def source_trials(root, manifest, pts_dir):
    if root.name != "mcd-rppg-spectral-development" or sha256(manifest) != MANIFEST_SHA256:
        raise ValueError("Expected the pinned video-only MCD development manifest and directory.")
    with manifest.open(encoding="utf-8-sig", newline="") as handle:
        rows = list(csv.DictReader(handle))
    expected_paths = [f"video/{subject}_FullHDwebcam_after.avi" for subject in SUBJECTS]
    if [row["path"] for row in rows] != expected_paths or any(
        row["revision"] != REVISION for row in rows
    ):
        raise ValueError("Expected the six registered public development clips in order.")
    for subject, row in zip(SUBJECTS, rows):
        source = root / row["path"]
        if source.resolve().parent != root / "video" or source.stat().st_size != int(row["bytes"]):
            raise ValueError(f"{subject}: unexpected original video path or size.")
        if sha256(source) != row["sha256"]:
            raise ValueError(f"{subject}: source video checksum mismatch.")
        pts_path = pts_dir / f"{subject}.csv"
        pts = np.loadtxt(pts_path, delimiter=",", ndmin=1)
        if pts.ndim != 1 or len(pts) < 2 or not np.isfinite(pts).all() or (
            pts[0] != 0 or np.any(np.diff(pts) <= 0)
        ):
            raise ValueError(f"{subject}: invalid verified source PTS sidecar.")
        boundary = int(np.searchsorted(pts, END_SECONDS))
        if boundary >= len(pts) or boundary == 0:
            raise ValueError(f"{subject}: source PTS lacks the excluded 60-second boundary.")
        yield subject, source, row["sha256"], pts[:boundary + 1], sha256(pts_path)


def observations(rgb, stamp_ms, landmarker):
    height, width = rgb.shape[:2]
    result, elapsed = timed(landmarker.detect_for_video,
                            mp.Image(image_format=mp.ImageFormat.SRGB, data=rgb), stamp_ms)
    faces = result.face_landmarks
    points = np.asarray([(item.x * width, item.y * height) for item in faces[0]]) if len(faces) == 1 else None
    detections = []
    if points is not None and points.shape[0] > max(map(max, LANDMARK_GROUPS)) and np.isfinite(points).all():
        lower = points.min(axis=0)
        detections = [(np.concatenate((lower, points.max(axis=0) - lower)), "")]
    if len(faces) > 1:
        metadata = None, "", "ambiguous"
    elif len(faces) == 1 and not detections:
        metadata = None, "", "invalid_landmarks"
    else:
        metadata = face_record(detections, width, height)
    box, confidence, status = metadata
    face_fields = [int(box is not None), confidence, *(box or ("",) * 4), len(faces), status, f"{elapsed:.4f}"]
    for candidate in OUTPUT_CANDIDATES:
        regions = [contour_roi(rgb, points[list(indices)], candidate == "landmark_polygon")
                   if box is not None else None for indices in LANDMARK_GROUPS]
        yield candidate, face_fields, regions


def measure_video(subject, source, expected_pts, model, output):
    out = output / subject
    out.mkdir()
    options = vision.FaceLandmarkerOptions(
        base_options=tasks.BaseOptions(model_asset_path=str(model), delegate=tasks.BaseOptions.Delegate.CPU),
        running_mode=vision.RunningMode.VIDEO,
        num_faces=2,
    )
    counts = {candidate: np.zeros(5, dtype=np.int64) for candidate in OUTPUT_CANDIDATES}
    paths = {candidate: out / f"{candidate}.csv" for candidate in OUTPUT_CANDIDATES}
    maximum_error = 0.0
    stamp_ms = -1
    count = 0
    checked_boundary = False
    with ExitStack() as stack:
        video = stack.enter_context(av.open(str(source)))
        stream = video.streams.video[0]
        stream.codec_context.thread_count = 1
        model_instance = stack.enter_context(vision.FaceLandmarker.create_from_options(options))
        writers = {}
        for candidate, path in paths.items():
            handle = stack.enter_context(path.with_suffix(".pending").open("x", newline="", encoding="utf-8"))
            writers[candidate] = csv.writer(handle)
            writers[candidate].writerow(COLUMNS)
        for frame in video.decode(stream):
            if frame.pts is None or frame.time_base is None or frame.is_corrupt or (
                frame.width, frame.height
            ) != FRAME_SIZE:
                raise ValueError(f"{subject}: corrupt frame, missing PTS, or unexpected original dimensions.")
            seconds = float(frame.pts * frame.time_base)
            if not isfinite(seconds) or count >= expected_pts.size:
                raise ValueError(f"{subject}: unexpected decoded PTS or frame count.")
            error = abs(seconds - expected_pts[count])
            if error > PTS_TOLERANCE_SECONDS:
                raise ValueError(f"{subject}: PTS mismatch at frame {count + 1}: {error:.9g} s.")
            maximum_error = max(maximum_error, error)
            if count == expected_pts.size - 1:
                checked_boundary = seconds >= END_SECONDS
                break
            millis = round(seconds * 1000)
            if millis <= stamp_ms or seconds >= END_SECONDS:
                raise ValueError(f"{subject}: non-increasing MediaPipe clock or early boundary.")
            stamp_ms = millis
            count += 1
            rgb = frame.to_ndarray(format="rgb24")
            for candidate, face, regions in observations(rgb, stamp_ms, model_instance):
                row = [count, f"{seconds:.17g}", frame.width, frame.height, *face]
                roi_valid = [region is not None for region in regions]
                for region in regions:
                    row.extend((*region[:-1], "") if region is not None else INVALID_ROI)
                writers[candidate].writerow(row)
                counts[candidate] += [face[0], all(roi_valid), *roi_valid]
        if count != expected_pts.size - 1 or not checked_boundary:
            raise ValueError(f"{subject}: decoded interval or excluded end boundary is incomplete.")
    for path in paths.values():
        path.with_suffix(".pending").replace(path)
    return paths, count, maximum_error, counts


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ("data-root", "manifest", "pts-dir", "model", "output"):
        parser.add_argument("--" + option, required=True, type=Path)
    args = parser.parse_args()
    verify_model(args.model, "landmarker")
    trials = list(source_trials(args.data_root.resolve(), args.manifest, args.pts_dir))
    cv2.setNumThreads(1)
    output = args.output.resolve()
    output.mkdir()
    versions = [version("mediapipe"), version("av"), cv2.__version__, np.__version__]
    failures = 0
    with ((output / "attempts.csv").open("x", newline="", encoding="utf-8") as attempts,
          (output / "provenance.csv").open("x", newline="", encoding="utf-8") as provenance):
        index_writer = csv.writer(attempts)
        index_writer.writerow(("video_id", "candidate", "csv_path"))
        summary = csv.writer(provenance)
        summary.writerow(("video_id", "candidate", "source_sha256", "sidecar_sha256", "model_sha256",
                          "mediapipe", "pyav", "opencv", "numpy", "frames", "max_pts_error_s",
                          "face_valid", "all_rois_valid", "forehead_valid", "left_cheek_valid",
                          "right_cheek_valid", "seconds_both_candidates", "status"))
        for subject, source, source_hash, expected, sidecar_hash in trials:
            started = perf_counter()
            try:
                outputs, count, error, counts = measure_video(subject, source, expected, args.model, output)
                status = "ok"
            except (ValueError, RuntimeError, OSError) as issue:
                failures += 1
                outputs, count, error, counts = {}, 0, float("nan"), {}
                status = f"{type(issue).__name__}: {issue}"
            wall_s = perf_counter() - started
            for candidate in OUTPUT_CANDIDATES:
                path = outputs.get(candidate)
                index_writer.writerow((subject, candidate, "" if path is None else path.relative_to(output).as_posix()))
                summary.writerow((subject, candidate, source_hash, sidecar_hash, MODEL_SPECS["landmarker"]["sha256"],
                                  *versions, count, error, *counts.get(candidate, [0] * 5), f"{wall_s:.3f}", status))
            attempts.flush()
            provenance.flush()
            print(f"{subject}: {count} frames; {wall_s:.3f}s; {status}", flush=True)
    return int(failures > 0)


if __name__ == "__main__":
    raise SystemExit(main())
