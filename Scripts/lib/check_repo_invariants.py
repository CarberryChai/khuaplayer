#!/usr/bin/env python3
"""Enforce repository structural, boundary, link, and lock invariants."""

from __future__ import annotations

import argparse
import hashlib
import json
import plistlib
import re
import subprocess
import sys
from pathlib import Path

MARKDOWN_LINK_RE = re.compile(r"!?\[[^\]]*\]\(([^)]+)\)")
FORBIDDEN_TRACKED_RULES: tuple[tuple[re.Pattern[str], str], ...] = (
    (
        re.compile(r"(^|/)[^/]+\.xcodeproj/"),
        "generated Xcode project is tracked; edit project.yml instead",
    ),
    (
        re.compile(r"^\.build(-ios)?/"),
        "build output directory is tracked",
    ),
    (
        re.compile(
            r"^ThirdParty/(downloads|dav1d-min|speex-min|ffmpeg-min|subtitles-min|sparkle-min|ios)/"
        ),
        "generated dependency cache/artifact is tracked",
    ),
    (
        re.compile(r"\.(p8|p12|cer|mobileprovision|provisionprofile)$"),
        "signing key, certificate, or provisioning profile must not be tracked; "
        "keep outside the repo in Keychain or CI secrets",
    ),
)

REQUIRED_IOS_GCC_DEFINES = (
    "SP_ENHANCE=0",
    "SP_SUBTITLES=0",
    "SP_THUMBNAILER=0",
    "SP_NETWORK_IO=1",
)
FORBIDDEN_IOS_SWIFT_CONDITIONS = ("SP_ENHANCE", "SP_SUBTITLES", "SP_THUMBNAILER")
FORBIDDEN_IOS_PROJECT_REFS = (
    "Modules/Captions",
    "Modules/VideoEnhancement",
    "Platform/macOS",
)
REQUIRED_IOS_BRIDGE_EXCLUDES = (
    "SPSubtitleRenderer.mm",
    "SPSubtitleCompositor.cpp",
    "SPTimelineThumbnailer.mm",
    "SPCaptionAudioReader.mm",
    "SPCaptionSubtitleReader.mm",
)
REQUIRED_NOTICE_ACKNOWLEDGMENTS = ("Independent JPEG Group", "FreeType")


def check_markdown_links(root: Path, tracked_files: list[str]) -> list[str]:
    """Verify every relative markdown link outside fenced code blocks resolves."""
    errors: list[str] = []
    for rel in tracked_files:
        if not rel.endswith(".md") or rel.startswith("ThirdParty/Licenses/"):
            continue
        md_path = root / rel
        if not md_path.is_file():
            continue
        in_fence = False
        for lineno, line in enumerate(
            md_path.read_text(encoding="utf-8").splitlines(), 1
        ):
            if line.lstrip().startswith("```"):
                in_fence = not in_fence
                continue
            if in_fence:
                continue
            for match in MARKDOWN_LINK_RE.finditer(line):
                raw = match.group(1).strip().split()[0]
                if raw.startswith(("http://", "https://", "mailto:", "#")):
                    continue
                target = raw.split("#", 1)[0]
                if not target:
                    continue
                resolved = (md_path.parent / target).resolve()
                if not resolved.exists():
                    errors.append(
                        f"{rel}:{lineno}: broken relative link '{raw}' "
                        "(update path or remove dead link)"
                    )
    return errors


def check_forbidden_tracked_artifacts(tracked_files: list[str]) -> list[str]:
    """Reject tracked build outputs, Xcode projects, dependency caches, and secrets."""
    errors: list[str] = []
    for rel in tracked_files:
        for pattern, message in FORBIDDEN_TRACKED_RULES:
            if pattern.search(rel):
                errors.append(f"{rel}: {message}")
    return errors


def check_ios_project_boundaries(root: Path) -> list[str]:
    """Enforce iOS compile-time feature exclusions in Apps/Mobile/project.yml."""
    project_path = root / "Apps/Mobile/project.yml"
    if not project_path.is_file():
        return ["Apps/Mobile/project.yml: missing iOS project specification"]

    text = project_path.read_text(encoding="utf-8")
    errors: list[str] = []

    gcc_match = re.search(r"^\s*GCC_PREPROCESSOR_DEFINITIONS:\s*(.+)$", text, re.M)
    if not gcc_match:
        errors.append(
            "Apps/Mobile/project.yml: missing GCC_PREPROCESSOR_DEFINITIONS"
        )
    else:
        gcc_line = gcc_match.group(1)
        for token in REQUIRED_IOS_GCC_DEFINES:
            if token not in gcc_line:
                errors.append(
                    f"Apps/Mobile/project.yml: GCC_PREPROCESSOR_DEFINITIONS must define {token}"
                )

    swift_match = re.search(
        r"^\s*SWIFT_ACTIVE_COMPILATION_CONDITIONS:\s*(.+)$", text, re.M
    )
    if not swift_match:
        errors.append(
            "Apps/Mobile/project.yml: missing SWIFT_ACTIVE_COMPILATION_CONDITIONS"
        )
    else:
        swift_line = swift_match.group(1)
        if "SP_NETWORK_IO" not in swift_line:
            errors.append(
                "Apps/Mobile/project.yml: SWIFT_ACTIVE_COMPILATION_CONDITIONS must define SP_NETWORK_IO"
            )
        for forbidden in FORBIDDEN_IOS_SWIFT_CONDITIONS:
            if re.search(rf"\b{re.escape(forbidden)}\b", swift_line):
                errors.append(
                    f"Apps/Mobile/project.yml: SWIFT_ACTIVE_COMPILATION_CONDITIONS must not define {forbidden}"
                )

    for ref in FORBIDDEN_IOS_PROJECT_REFS:
        if ref in text:
            errors.append(
                f"Apps/Mobile/project.yml: iOS target must not reference desktop-only path {ref}"
            )

    for filename in REQUIRED_IOS_BRIDGE_EXCLUDES:
        if not re.search(rf"^\s*-\s*{re.escape(filename)}\s*$", text, re.M):
            errors.append(
                f"Apps/Mobile/project.yml: must exclude desktop-only Bridge source {filename}"
            )

    return errors


def check_ios_vault_plist(root: Path) -> list[str]:
    """Ensure iOS private vault disables iTunes file sharing and open-in-place."""
    plist_path = root / "Apps/Mobile/Info.plist"
    if not plist_path.is_file():
        return ["Apps/Mobile/Info.plist: missing iOS Info.plist"]
    try:
        with plist_path.open("rb") as handle:
            plist = plistlib.load(handle)
    except (OSError, plistlib.InvalidFileException) as exc:
        return [f"Apps/Mobile/Info.plist: invalid plist ({exc})"]

    errors: list[str] = []
    for key in ("UIFileSharingEnabled", "LSSupportsOpeningDocumentsInPlace"):
        if plist.get(key) is not False:
            errors.append(
                f"Apps/Mobile/Info.plist: {key} must be false to preserve private vault isolation"
            )
    return errors


def check_ffmpeg_patches_lock(root: Path) -> list[str]:
    """Verify Scripts/patches/*.patch matches ThirdParty/deps.lock.json and SHA-256."""
    lock_path = root / "ThirdParty/deps.lock.json"
    if not lock_path.is_file():
        return ["ThirdParty/deps.lock.json: missing dependency lock"]
    try:
        lock = json.loads(lock_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return [f"ThirdParty/deps.lock.json: invalid JSON ({exc})"]

    errors: list[str] = []
    patches = lock.get("dependencies", {}).get("ffmpeg", {}).get("patches", [])
    if not isinstance(patches, list):
        return ["ThirdParty/deps.lock.json: dependencies.ffmpeg.patches must be a list"]

    locked_paths: set[str] = set()
    for entry in patches:
        if not isinstance(entry, dict) or "path" not in entry or "sha256" not in entry:
            errors.append(
                "ThirdParty/deps.lock.json: invalid FFmpeg patch entry (expected path and sha256)"
            )
            continue
        rel = entry["path"]
        locked_paths.add(rel)
        patch_file = root / rel
        if not patch_file.is_file():
            errors.append(
                f"{rel}: locked patch missing on disk "
                "(remove or add the patch and its deps.lock.json entry together)"
            )
            continue
        actual_sha = hashlib.sha256(patch_file.read_bytes()).hexdigest()
        if actual_sha != entry["sha256"]:
            errors.append(
                f"{rel}: SHA-256 {actual_sha} does not match deps.lock.json {entry['sha256']}"
            )

    patches_dir = root / "Scripts/patches"
    disk_paths = (
        {p.relative_to(root).as_posix() for p in patches_dir.glob("*.patch")}
        if patches_dir.is_dir()
        else set()
    )
    for extra in sorted(disk_paths - locked_paths):
        errors.append(
            f"{extra}: patch on disk is missing from ThirdParty/deps.lock.json "
            "(remove or add the patch and its deps.lock.json entry together)"
        )
    for missing in sorted(locked_paths - disk_paths):
        if (root / missing).is_file():
            errors.append(
                f"{missing}: locked patch must live under Scripts/patches/*.patch"
            )
    return errors


def check_notice_acknowledgments(root: Path) -> list[str]:
    """Verify required third-party acknowledgments exist in both notice indexes."""
    errors: list[str] = []
    for rel in ("THIRD_PARTY_NOTICES.md", "ThirdParty/Licenses/THIRD_PARTY_NOTICES.txt"):
        path = root / rel
        if not path.is_file():
            errors.append(f"{rel}: missing third-party notice index")
            continue
        text = path.read_text(encoding="utf-8")
        for token in REQUIRED_NOTICE_ACKNOWLEDGMENTS:
            if token not in text:
                errors.append(
                    f"{rel}: missing required acknowledgment '{token}'"
                )
    return errors


def collect_tracked_files(root: Path) -> list[str]:
    """Return git-tracked file paths relative to root."""
    result = subprocess.run(
        ["git", "-C", str(root), "ls-files"],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    return [line for line in result.stdout.splitlines() if line]


def run_all_checks(root: Path, tracked_files: list[str]) -> list[str]:
    """Run every repository invariant check and return all errors."""
    errors: list[str] = []
    errors.extend(check_markdown_links(root, tracked_files))
    errors.extend(check_forbidden_tracked_artifacts(tracked_files))
    errors.extend(check_ios_project_boundaries(root))
    errors.extend(check_ios_vault_plist(root))
    errors.extend(check_ffmpeg_patches_lock(root))
    errors.extend(check_notice_acknowledgments(root))
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parents[2],
        help="repository root (defaults to parent of Scripts/lib)",
    )
    parser.add_argument(
        "--tracked-file",
        action="append",
        dest="tracked_files",
        help="override tracked file list (repeatable; defaults to git ls-files)",
    )
    args = parser.parse_args(argv)
    root = args.root.resolve()
    tracked_files = (
        args.tracked_files
        if args.tracked_files is not None
        else collect_tracked_files(root)
    )
    errors = run_all_checks(root, tracked_files)
    if errors:
        for err in errors:
            print(f"error: {err}", file=sys.stderr)
        return 1
    print("Repository invariants passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
