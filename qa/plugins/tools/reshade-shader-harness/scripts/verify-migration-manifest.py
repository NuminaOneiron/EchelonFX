#!/usr/bin/env python3
"""Verify the completed ReShade Harness-to-QA migration by Git blob identity.

The manifest records every tracked source path from the original development
commit and the corresponding destination blob after relocation or adaptation.
This check verifies all migrated destination bytes and can enforce that the
former top-level Harness/ directory is absent.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[4]
MANIFEST_PATH = REPO_ROOT / "qa" / "integrations" / "reshade" / "migration-manifest.json"
SOURCE_PREFIX = "Harness/"
DESTINATION_PREFIX = "qa/integrations/reshade/"


def git_blob_sha1(data: bytes) -> str:
    """Calculate the object ID Git assigns to a blob containing these bytes."""
    header = b"blob " + str(len(data)).encode("ascii") + bytes([0])
    return hashlib.sha1(header + data).hexdigest()


def safe_relative_path(value: object) -> bool:
    """Reject absolute paths, traversal segments, and non-POSIX separators."""
    if not isinstance(value, str) or not value or chr(92) in value:
        return False
    parts = value.split("/")
    return not value.startswith("/") and all(part not in ("", ".", "..") for part in parts)


def verify_manifest(require_legacy_absent: bool) -> list[str]:
    errors: list[str] = []
    try:
        manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return [f"cannot read migration manifest: {exc}"]

    if manifest.get("schema_version") != 1:
        errors.append("unsupported migration manifest schema_version")
    if manifest.get("cutover_status") != "legacy-directory-removed":
        errors.append("manifest does not describe the completed directory cutover")

    source = manifest.get("source", {})
    destination = manifest.get("destination", {})
    entries = manifest.get("entries")
    if source.get("directory") != SOURCE_PREFIX:
        errors.append("unexpected source directory in migration manifest")
    if destination.get("directory") != DESTINATION_PREFIX:
        errors.append("unexpected destination directory in migration manifest")
    if not isinstance(entries, list):
        return errors + ["migration manifest entries must be an array"]

    source_count = source.get("tracked_file_count")
    destination_count = destination.get("tracked_migrated_file_count")
    if not isinstance(source_count, int) or not isinstance(destination_count, int):
        errors.append("migration source/destination file counts must be integers")
    elif len(entries) != source_count or len(entries) != destination_count:
        errors.append(
            f"migration file-count mismatch: entries={len(entries)}, "
            f"source={source_count}, destination={destination_count}"
        )

    source_paths: set[str] = set()
    destination_paths: set[str] = set()
    byte_identical = 0
    adapted = 0
    root = REPO_ROOT.resolve()

    for index, entry in enumerate(entries):
        if not isinstance(entry, dict):
            errors.append(f"entry {index} must be an object")
            continue
        source_path = entry.get("source_path")
        destination_path = entry.get("destination_path")
        if not safe_relative_path(source_path) or not source_path.startswith(SOURCE_PREFIX):
            errors.append(f"entry {index}: unsafe or invalid source path")
            continue
        if not safe_relative_path(destination_path) or not destination_path.startswith(DESTINATION_PREFIX):
            errors.append(f"entry {index}: unsafe or invalid destination path")
            continue
        expected_destination = DESTINATION_PREFIX + source_path[len(SOURCE_PREFIX):]
        if destination_path != expected_destination:
            errors.append(f"entry {index}: source/destination mapping mismatch")
            continue
        if source_path in source_paths or destination_path in destination_paths:
            errors.append(f"entry {index}: duplicate source or destination path")
            continue
        source_paths.add(source_path)
        destination_paths.add(destination_path)

        relative_parts = destination_path.split("/")
        target = (root / Path(*relative_parts)).resolve()
        try:
            target.relative_to(root)
        except ValueError:
            errors.append(f"entry {index}: destination escapes repository root")
            continue
        try:
            content = target.read_bytes()
        except OSError as exc:
            errors.append(f"missing destination {destination_path}: {exc}")
            continue

        actual_size = len(content)
        actual_blob = git_blob_sha1(content)
        if actual_size != entry.get("destination_size_bytes"):
            errors.append(f"destination size mismatch: {destination_path}")
        if actual_blob != entry.get("destination_blob_sha1"):
            errors.append(f"destination Git blob mismatch: {destination_path}")

        source_blob = entry.get("source_blob_sha1")
        destination_blob = entry.get("destination_blob_sha1")
        expected_status = "byte-identical" if source_blob == destination_blob else "adapted"
        if entry.get("status") != expected_status:
            errors.append(f"recorded migration status mismatch: {destination_path}")
        if expected_status == "byte-identical":
            byte_identical += 1
        else:
            adapted += 1

    if byte_identical != destination.get("byte_identical_count"):
        errors.append("byte-identical file count does not match manifest summary")
    if adapted != destination.get("adapted_count"):
        errors.append("adapted file count does not match manifest summary")

    if require_legacy_absent and (root / "Harness").exists():
        errors.append("legacy top-level Harness/ directory is still present")

    if not errors:
        print(
            f"migration manifest: {len(entries)} destinations verified "
            f"({byte_identical} byte-identical, {adapted} adapted)"
        )
        if require_legacy_absent:
            print("legacy directory: absent")
    return errors


def self_test() -> list[str]:
    """Check Git's blob hash test vector and repository-relative path guard."""
    failures: list[str] = []
    if git_blob_sha1(b"hello\n") != "ce013625030ba8dba906f756967f9e9ca394464a":
        failures.append("Git blob SHA-1 test vector failed")
    if not safe_relative_path("qa/integrations/reshade/README.md"):
        failures.append("valid repository-relative path was rejected")
    if safe_relative_path("../Harness/README.md"):
        failures.append("parent traversal path was accepted")
    if safe_relative_path("/absolute/path"):
        failures.append("absolute path was accepted")
    if safe_relative_path("qa" + chr(92) + "integrations" + chr(92) + "reshade"):
        failures.append("backslash path was accepted")
    return failures


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true", help="run deterministic verifier tests")
    parser.add_argument(
        "--require-legacy-absent",
        action="store_true",
        help="require that the original top-level Harness/ directory is absent",
    )
    args = parser.parse_args()

    if args.self_test:
        failures = self_test()
        if failures:
            for failure in failures:
                print(f"FAIL: {failure}")
            return 1
        print("migration verifier self-test: 5/5 passed")
        return 0

    failures = verify_manifest(args.require_legacy_absent)
    if failures:
        for failure in failures:
            print(f"FAIL: {failure}")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
