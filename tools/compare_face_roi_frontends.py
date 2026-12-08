"""Export raw RGB skin observations from face ROI candidates on UBFC development clips."""

import argparse
from concurrent.futures import ProcessPoolExecutor
from contextlib import ExitStack
import csv
import hashlib
from importlib.metadata import version
from functools import partial
import json
from math import ceil, floor, isfinite
from pathlib import Path
import re
from statistics import median
from time import perf_counter_ns

import av
import cv2
import mediapipe as mp
from mediapipe.tasks import python as tasks
from mediapipe.tasks.python import vision
import numpy as np


ROOT = Path(__file__).resolve().parents[1]
REGIONS = ("forehead", "left_cheek", "right_cheek")
# Use the team's existing forehead and image-left/image-right cheek topology.
LANDMARK_GROUPS = (
    (109, 10, 338, 297, 332, 333, 299, 9, 69, 104, 103),
    (50, 101, 205, 187, 123, 116, 117, 118),
    (280, 330, 425, 411, 352, 345, 346, 347),
)
MODEL_SPECS = {
    "yolo": {
        "sha256": "eb244a06e36999db732b317c2b30fa113cd6cfc1a397eaf738f2d6f33c01f640",
        "artifact_url": "https://github.com/yakhyo/yolov5-face-onnx-inference/releases/tag/weights",
        "research_url": "https://arxiv.org/abs/2105.12931",
        "license": "Upstream YOLO5Face GPL-3.0; ONNX release does not separately state asset terms",
        "license_url": "https://github.com/deepcam-cn/yolov5-face/blob/master/LICENSE",
    },
    "yunet": {
        "sha256": "8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4",
        "artifact_url": "https://github.com/opencv/opencv_zoo/tree/47534e27c9851bb1128ccc0102f1145e27f23f98/models/face_detection_yunet",
        "research_url": "https://doi.org/10.1007/s11633-023-1423-y",
        "license": "MIT",
        "license_url": "https://github.com/opencv/opencv_zoo/blob/47534e27c9851bb1128ccc0102f1145e27f23f98/models/face_detection_yunet/LICENSE",
    },
    "landmarker": {
        "sha256": "64184e229b263107bc2b804c6625db1341ff2bb731874b0bcc2fe6544e0bc9ff",
        "artifact_url": "https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/1/face_landmarker.task",
        "research_url": "https://arxiv.org/abs/1907.06724",
        "license": "Apache-2.0",
        "license_url": "https://huggingface.co/litert-community/MediaPipe-FaceLandmarker",
    },
}
CANDIDATES = ("cascade_rectangle", "yolo_rectangle", "yunet_rectangle",
              "landmark_rectangle", "landmark_polygon")
FRAME_COLUMNS = (
    "frame_index", "time_s", "frame_width", "frame_height", "face_valid",
    "face_confidence", "face_x", "face_y", "face_width", "face_height",
    "face_detections", "face_status", "detector_ms",
)
ROI_COLUMNS = ("r", "g", "b", "pixels", "valid", "x", "y", "width", "height", "polygon")
COLUMNS = FRAME_COLUMNS + tuple(f"{region}_{key}" for region in REGIONS for key in ROI_COLUMNS)
YOLO_CONFIG = (640, 0.25, 0.45)
YUNET_CONFIG = (0.6, 0.3, 200)


def verify_model(path, spec):
    with path.open("rb") as model:
        actual = hashlib.file_digest(model, "sha256").hexdigest()
    if actual != MODEL_SPECS[spec]["sha256"]:
        raise ValueError(f"Model hash mismatch for {spec}: {actual}")


def permitted_trials(manifest):
    entries = json.loads(manifest.read_text(encoding="utf-8-sig"))
    if any(row["split"] != "development" for row in entries):
        raise ValueError("The input manifest must contain development rows only.")
    trials = [row for row in entries if (row["start_s"], row["end_s"]) == (0, 30)]
    development_root = (ROOT / "data/public/ubfc-dataset2").resolve()
    if len(trials) != 28 or len({trial["video_id"] for trial in trials}) != 28:
        raise ValueError("Expected the registered 28 distinct UBFC development clips.")
    for trial in trials:
        subject = trial["video_id"]
        if not re.fullmatch(r"subject\d+", subject):
            raise ValueError("Unexpected UBFC video identifier.")
        expected_video = development_root / subject / "vid.avi"
        if (trial["split"], trial["subject_id"], trial["start_s"], trial["end_s"]) != (
                "development", f"UBFC-{subject}", 0, 30
        ) or Path(trial["video_file"]).resolve() != expected_video:
            raise ValueError("Use the registered [0,30) development manifest and original videos.")
    return trials


def contour_roi(rgb, points, use_polygon):
    """Measure a landmark convex hull or its bounding rectangle in native pixels."""
    height, width = rgb.shape[:2]
    if not np.isfinite(points).all() or np.any(points < 0) or (
            np.any(points[:, 0] >= width) or np.any(points[:, 1] >= height)
    ):
        return None
    hull = cv2.convexHull(np.floor(points).astype(np.int32)).reshape(-1, 2)
    if len(hull) < 3 or cv2.contourArea(hull) <= 0:
        return None
    box = cv2.boundingRect(hull)
    return measure_roi(rgb, box, hull if use_polygon else None)


def measure_roi(rgb, box, hull=None):
    x, y, width, height = box
    if x < 0 or y < 0 or width < 2 or height < 2 or (
            x + width > rgb.shape[1] or y + height > rgb.shape[0]
    ):
        return None
    crop = rgb[y:y + height, x:x + width]
    if hull is not None:
        mask = np.zeros((height, width), np.uint8)
        cv2.fillConvexPoly(mask, hull - np.array((x, y), dtype=np.int32), 1)
        pixels = crop[mask != 0]
    else:
        pixels = crop.reshape(-1, 3)
    if len(pixels) < 20:
        return None
    return tuple(pixels.mean(axis=0)) + (len(pixels), 1, x, y, width, height,
                                        "" if hull is None else json.dumps(hull.tolist(), separators=(",", ":")))


def detect_yolo(rgb, model):
    """Decode the pinned single-class YOLO5Face export output."""
    size, min_score, nms_iou = YOLO_CONFIG
    height, width = rgb.shape[:2]
    scale = min(size / height, size / width)
    resized = cv2.resize(rgb, (round(width * scale), round(height * scale)))
    x_pad = (size - resized.shape[1]) // 2
    y_pad = (size - resized.shape[0]) // 2
    image = np.full((size, size, 3), 114, np.uint8)
    image[y_pad:y_pad + resized.shape[0], x_pad:x_pad + resized.shape[1]] = resized
    blob = cv2.dnn.blobFromImage(image, 1 / 255.0)
    prediction = model(blob)
    if prediction.ndim != 3 or prediction.shape[0] != 1 or prediction.shape[-1] != 16:
        raise ValueError(f"Unexpected YOLO5Face output shape: {prediction.shape}")
    prediction = prediction[0]
    confidence = prediction[:, 4] * prediction[:, 15]
    accepted = confidence >= min_score
    raw_boxes = prediction[accepted, :4].copy()
    scores = confidence[accepted]
    if not len(raw_boxes):
        return []
    raw_boxes[:, :2] -= raw_boxes[:, 2:] / 2
    raw_boxes[:, :2] -= (x_pad, y_pad)
    boxes = raw_boxes / scale
    kept = cv2.dnn.NMSBoxes(boxes.tolist(), scores.tolist(), min_score, nms_iou)
    return [(boxes[index], float(scores[index])) for index in np.asarray(kept, dtype=int).ravel()]


def yolo_model(path):
    model = cv2.dnn.readNetFromONNX(str(path))

    def predict(blob):
        model.setInput(blob)
        return model.forward()

    return predict


def face_box(box, width, height):
    x, y, box_width, box_height = box
    if not all(map(isfinite, box)):
        return None
    left, top = max(0, floor(x)), max(0, floor(y))
    right, bottom = min(width, ceil(x + box_width)), min(height, ceil(y + box_height))
    return (left, top, right - left, bottom - top) if right - left >= 2 and bottom - top >= 2 else None


def face_record(detections, width, height):
    if len(detections) != 1:
        return None, "", "missing" if not detections else "ambiguous"
    coords, confidence = detections[0]
    box = face_box(coords, width, height)
    return box, confidence, "observed" if box is not None else "invalid_box"


def rectangle_rois(rgb, box, fractions):
    if box is None:
        return [None] * len(REGIONS)
    x, y, width, height = box
    return [measure_roi(rgb, (x + round(rx * width), y + round(ry * height),
                             round(rw * width), round(rh * height)))
            for rx, ry, rw, rh in fractions]


def timed(call, *args):
    start = perf_counter_ns()
    value = call(*args)
    return value, (perf_counter_ns() - start) / 1e6


def frame_outputs(rgb, stamp_ms, models, fractions):
    height, width = rgb.shape[:2]
    bgr = cv2.cvtColor(rgb, cv2.COLOR_RGB2BGR)
    cascade, yolo, yunet, landmarks = models
    boxes, cascade_ms = timed(cascade.detectMultiScale, cv2.cvtColor(rgb, cv2.COLOR_RGB2GRAY),
                              1.1, 4)
    yolo_faces, yolo_ms = timed(detect_yolo, rgb, yolo)
    (_, rows), yunet_ms = timed(yunet.detect, bgr)
    face_inputs = (
        ("cascade_rectangle", [(box, "") for box in boxes], cascade_ms),
        ("yolo_rectangle", yolo_faces, yolo_ms),
        ("yunet_rectangle", [(row[:4], float(row[-1])) for row in rows] if rows is not None else [], yunet_ms),
    )
    for name, faces, duration in face_inputs:
        metadata = face_record(faces, width, height)
        yield name, metadata, len(faces), duration, rectangle_rois(rgb, metadata[0], fractions)

    result, landmark_ms = timed(landmarks.detect_for_video,
                                mp.Image(image_format=mp.ImageFormat.SRGB, data=rgb), stamp_ms)
    observed = result.face_landmarks
    points = None
    detections = []
    if len(observed) == 1:
        points = np.asarray([(item.x * width, item.y * height) for item in observed[0]])
        if np.isfinite(points).all():
            lower = points.min(axis=0)
            extent = points.max(axis=0) - lower
            detections = [(np.concatenate((lower, extent)), "")]
    if len(observed) > 1:
        metadata = None, "", "ambiguous"
    else:
        metadata = face_record(detections, width, height)
    for kind in ("rectangle", "polygon"):
        rois = ([contour_roi(rgb, points[list(indices)], kind == "polygon") for indices in LANDMARK_GROUPS]
                if points is not None and metadata[0] is not None else [None] * len(REGIONS))
        yield f"landmark_{kind}", metadata, len(observed), landmark_ms, rois


def extract_trial(trial, assets, output_dir, duration, fractions, cascade_path):
    start = perf_counter_ns()
    cv2.setNumThreads(2)
    output_paths = {name: output_dir / f"{trial['video_id']}_{name}.csv" for name in CANDIDATES}
    with ExitStack() as stack:
        video = stack.enter_context(av.open(trial["video_file"]))
        landmarker = stack.enter_context(vision.FaceLandmarker.create_from_options(
            vision.FaceLandmarkerOptions(
                base_options=tasks.BaseOptions(model_asset_path=str(assets["landmarker"])),
                running_mode=vision.RunningMode.VIDEO, num_faces=2)))
        cascade = cv2.CascadeClassifier(str(cascade_path))
        if cascade.empty():
            raise ValueError("Could not load the OpenCV frontal face cascade.")
        yunet = cv2.FaceDetectorYN_create(str(assets["yunet"]), "", (640, 480), *YUNET_CONFIG,
                                         cv2.dnn.DNN_BACKEND_OPENCV, cv2.dnn.DNN_TARGET_CPU)
        models = cascade, yolo_model(assets["yolo"]), yunet, landmarker
        writers = {}
        tallies = {name: [0, 0, 0, []] for name in CANDIDATES}
        for name, path in output_paths.items():
            pending = path.with_suffix(".csv.pending")
            writers[name] = csv.writer(stack.enter_context(pending.open("x", newline="", encoding="utf-8")))
            writers[name].writerow(COLUMNS)
        count = 0
        origin = None
        last_ms = -1
        for frame in video.decode(video=0):
            if frame.time is None or not isfinite(frame.time) or frame.is_corrupt:
                raise ValueError(f"{trial['video_id']}: corrupted frame or missing presentation time.")
            if (frame.width, frame.height) != (640, 480):
                raise ValueError("The registered UBFC development input is expected at 640×480.")
            if origin is None:
                origin = frame.time
            seconds = frame.time - origin
            if seconds >= duration:
                break
            millis = round(seconds * 1000)
            if millis <= last_ms:
                raise ValueError("Presentation times must increase at model clock resolution.")
            last_ms = millis
            count += 1
            rgb = frame.to_ndarray(format="rgb24")
            for name, (box, confidence, face_status), faces, elapsed, rois in frame_outputs(rgb, millis, models, fractions):
                geometry = ("",) * 4 if box is None else box
                row = [count, f"{seconds:.9f}", frame.width, frame.height, int(box is not None),
                       confidence, *geometry, faces, face_status, f"{elapsed:.4f}"]
                for roi in rois:
                    row.extend(roi if roi is not None else ("", "", "", 0, 0, "", "", "", "", ""))
                writers[name].writerow(row)
                state = tallies[name]
                state[0] += int(box is not None)
                state[1] += int(all(roi is not None for roi in rois))
                state[2] += int(face_status == "ambiguous")
                state[3].append(elapsed)
        if not count:
            raise ValueError(f"{trial['video_id']}: selected interval has no frames.")
    for path in output_paths.values():
        path.with_suffix(".csv.pending").replace(path)
    wall_seconds = (perf_counter_ns() - start) / 1e9
    return [(trial["video_id"], name, count, state[0], state[1], state[2],
             median(state[3]), wall_seconds, "")
            for name, state in tallies.items()]


def record_trial(trial, **kwargs):
    try:
        return extract_trial(trial, **kwargs)
    except (OSError, RuntimeError, ValueError, cv2.error) as error:
        return [(trial["video_id"], name, 0, 0, 0, 0, "", "", str(error))
                for name in CANDIDATES]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("development_manifest", type=Path)
    parser.add_argument("output_dir", type=Path)
    parser.add_argument("--yolo", required=True, type=Path)
    parser.add_argument("--yunet", required=True, type=Path)
    parser.add_argument("--landmarker", required=True, type=Path)
    parser.add_argument("--limit", type=int, default=2)
    parser.add_argument("--duration-s", type=float, default=10)
    parser.add_argument("--workers", type=int, choices=(1, 2, 3, 4), default=1,
                        help="Use independent clip workers to share a multi-core CPU.")
    args = parser.parse_args()
    if not (1 <= args.limit <= 28 and 0 < args.duration_s <= 30):
        parser.error("Use 1–28 development clips and a window in (0,30] seconds.")
    trials = permitted_trials(args.development_manifest)[:args.limit]
    assets = {name: getattr(args, name) for name in MODEL_SPECS}
    for name, path in assets.items():
        verify_model(path, name)
    if args.output_dir.exists() and any(args.output_dir.iterdir()):
        parser.error("Use a fresh output directory to keep runs separate.")
    args.output_dir.mkdir(parents=True, exist_ok=True)
    freeze = json.loads((ROOT / "configs/frozen-evaluation-v1.json").read_text(encoding="utf-8"))
    fractions = freeze["roi_seed"]["fractions"]
    cascade_path = Path(cv2.data.haarcascades) / "haarcascade_frontalface_default.xml"
    packages = ["av", "mediapipe", "numpy", "opencv-contrib-python"]
    metadata = {
        "models": MODEL_SPECS,
        "packages": {name: version(name) for name in packages},
        "video_ids": [trial["video_id"] for trial in trials],
        "duration_s": args.duration_s,
        "workers": args.workers,
        "yolo_backend": "opencv_dnn",
        "yolo_config": YOLO_CONFIG,
        "yunet_config": YUNET_CONFIG,
        "cascade_sha256": hashlib.sha256(cascade_path.read_bytes()).hexdigest(),
        "roi_fractions": fractions,
        "measurement": "PTS seconds from first frame; decoded native RGB averages; zero-based bounding boxes; "
                       "landmark polygons are listed in native integer pixels; blank RGB means unavailable.",
        "comparison": "Same geometry for three box detectors. Same landmarks and hull bounds for rectangle vs polygon. "
                      "Exactly one face accepted for each frame; no geometry carried across missing observations.",
    }
    (args.output_dir / "run.json").write_text(json.dumps(metadata, indent=2) + "\n", encoding="utf-8")
    with (args.output_dir / "attempts.csv").open("x", newline="", encoding="utf-8") as file:
        writer = csv.writer(file)
        writer.writerow(("video_id", "candidate", "csv_path"))
        for trial in trials:
            video_id = trial["video_id"]
            writer.writerows((video_id, name, f"{video_id}_{name}.csv") for name in CANDIDATES)
    run_trial = partial(record_trial, assets=assets, output_dir=args.output_dir,
                        duration=args.duration_s, fractions=fractions, cascade_path=cascade_path)
    with ExitStack() as stack:
        file = stack.enter_context((args.output_dir / "coverage.csv").open("x", newline="", encoding="utf-8"))
        work = (map(run_trial, trials) if args.workers == 1 else
                stack.enter_context(ProcessPoolExecutor(max_workers=args.workers)).map(run_trial, trials))
        writer = csv.writer(file)
        writer.writerow(("video_id", "candidate", "frames", "face_observed", "all_rois_observed",
                         "ambiguous_frames", "detector_median_ms", "clip_runtime_s", "failure_reason"))
        failed = False
        for rows in work:
            writer.writerows(rows)
            file.flush()
            failed |= bool(rows[0][-1])
            print(f"{rows[0][0]}: {rows[0][-1] or 'complete'}", flush=True)
        if failed:
            raise SystemExit("One or more clips failed. See coverage.csv.")


if __name__ == "__main__":
    main()
