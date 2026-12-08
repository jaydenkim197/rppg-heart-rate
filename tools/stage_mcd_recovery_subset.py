"""Stage only the predeclared MCD-rPPG recovery video/PPG subset."""

import argparse
import csv
import hashlib
import json
from pathlib import Path
from urllib.request import urlopen


ROOT = Path(__file__).resolve().parent.parent
DESTINATION = ROOT / "data" / "public" / "mcd-rppg-independent"
DATASET = "kyegorov/mcd_rppg"
REVISION = "bf59b3cd1414c2a510d83c3125f16bb87d469ebb"
SUBJECTS = (1020, 1024, 1035, 1091, 1097, 1099)
LIMIT = 300 * 1024**2


def published_assets(directory, extension, revision, subjects):
    endpoint = f"https://huggingface.co/api/datasets/{DATASET}/tree/{revision}/{directory}"
    with urlopen(endpoint, timeout=45) as response:
        indexed = {row["path"]: row for row in json.load(response)}
    return [indexed[f"{directory}/{subject}_FullHDwebcam_after.{extension}"] for subject in subjects]


def validate(path, record):
    if path.stat().st_size != record["size"]:
        raise ValueError(f"Incomplete download: {record['path']}")
    with path.open("rb") as payload:
        digest = hashlib.file_digest(payload, "sha256").hexdigest()
    if "lfs" in record:
        if digest != record["lfs"]["oid"]:
            raise ValueError(f"LFS SHA-256 mismatch: {record['path']}")
    else:
        blob = hashlib.sha1(f"blob {record['size']}\0".encode("ascii"))
        with path.open("rb") as payload:
            blob.update(payload.read())
        if blob.hexdigest() != record["oid"]:
            raise ValueError(f"Git blob checksum mismatch: {record['path']}")
    return digest


def stage(record, destination, revision):
    path = destination / record["path"]
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.is_file():
        return validate(path, record)
    temporary = path.with_suffix(path.suffix + ".part")
    endpoint = f"https://huggingface.co/datasets/{DATASET}/resolve/{revision}/{record['path']}?download=true"
    with urlopen(endpoint, timeout=65) as response, temporary.open("wb") as output:
        length = 0
        while chunk := response.read(1024 * 1024):
            length += len(chunk)
            if length > record["size"]:
                raise ValueError(f"Download exceeds published size: {record['path']}")
            output.write(chunk)
    digest = validate(temporary, record)
    temporary.replace(path)
    return digest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--development", action="store_true", help="stage the separate spectral development cohort")
    args = parser.parse_args()
    destination, revision, subjects = DESTINATION, REVISION, SUBJECTS
    if args.development:
        design = json.loads((ROOT / "configs" / "recovery-spectral-development-v1.json").read_text(encoding="utf-8"))
        if design["dataset"] != DATASET or (design["camera_file_tag"], design["condition"]) != ("FullHDwebcam", "after"):
            raise ValueError("Unexpected development dataset or condition.")
        revision = design["dataset_revision"]
        subjects = tuple(map(int, design["subjects"]))
        if len(subjects) != 6 or any(subject <= max(SUBJECTS) for subject in subjects):
            raise ValueError("Development and independent subject sets must be separate.")
        destination = DESTINATION.with_name("mcd-rppg-spectral-development")
    assets = published_assets("video", "avi", revision, subjects) + published_assets("ppg_sync", "txt", revision, subjects)
    if sum(record["size"] for record in assets) > LIMIT:
        raise ValueError("Published subset exceeds the bounded download size.")
    destination.mkdir(parents=True, exist_ok=True)
    manifest = destination / "manifest.csv"
    temporary = manifest.with_suffix(".csv.part")
    with temporary.open("w", newline="", encoding="utf-8") as output:
        writer = csv.writer(output)
        writer.writerow(("path", "bytes", "revision", "published_git_blob", "sha256"))
        for record in assets:
            digest = stage(record, destination, revision)
            writer.writerow((record["path"], record["size"], revision, record["oid"], digest))
            print(f"verified {record['path']} ({record['size']} bytes)", flush=True)
    temporary.replace(manifest)


if __name__ == "__main__":
    main()
