#!/usr/bin/env python3

# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Lemon4ksan

"""
tools/licensing.py
Automated license header and LICENSE/NOTICE validation tool for clutch.

Usage:
    python tools/licensing.py              # Apply license headers to all repo source files
    python tools/licensing.py --check      # Verify LICENSE, NOTICE, and source headers (CI mode)
    python tools/licensing.py --dry-run    # Preview changes without modifying files
    python tools/licensing.py --ext .goose # Process only .goose files
"""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
from pathlib import Path

# Mapping of file extensions to comment prefix style
COMMENT_STYLES: dict[str, str] = {
    # C-family / Goose: //
    ".goose": "//",
    ".c": "//",
    ".cpp": "//",
    ".h": "//",
    ".hpp": "//",
    ".build": "//",
    # Scripting: #
    ".py": "#",
    ".sh": "#",
    ".ps1": "#",
    # Batch: ::
    ".bat": "::",
    ".cmd": "::",
}

# License header lines (without comment prefix)
HEADER_LINES = [
    "SPDX-License-Identifier: Apache-2.0",
    "Copyright (c) 2026 Lemon4ksan",
]

ALL_HEADER_MARKERS = set(HEADER_LINES)
COMMENT_MARKERS = ("//", "#", "::")

IGNORED_DIRS = {
    "bin",
    "build",
    ".git",
    ".lit",
    ".superpowers",
    ".worktrees",
    "__pycache__",
    "node_modules",
    "target",
    "vendor",
}


def is_ignored_path(file_path: Path, repo_root: Path) -> bool:
    """Returns True if any directory component under repo_root is ignored."""
    try:
        rel_parts = file_path.relative_to(repo_root).parts[:-1]
    except ValueError:
        rel_parts = file_path.parts[:-1]
    return any(part in IGNORED_DIRS for part in rel_parts)


def is_header_comment(line: str) -> bool:
    """Checks whether a line is a license header comment."""
    s = line.strip()
    s_lower = s.lower()
    return (
        s_lower.startswith(("rem ", "rem\t")) or any(s.startswith(m) for m in COMMENT_MARKERS)
    ) and any(h in s for h in ALL_HEADER_MARKERS)


def verify_root_license_files(repo_root: Path) -> list[tuple[str, str]]:
    """Checks repository-root LICENSE and NOTICE files. Returns list of (file, error)."""
    failures: list[tuple[str, str]] = []

    license_path = repo_root / "LICENSE"
    if not license_path.is_file():
        failures.append(("LICENSE", "missing Apache-2.0 LICENSE file at repository root"))
    else:
        try:
            text = license_path.read_text(encoding="utf-8", errors="replace")
        except Exception as exc:
            failures.append(("LICENSE", f"error reading LICENSE: {exc}"))
        else:
            if "Apache License" not in text or "Version 2.0, January 2004" not in text:
                failures.append(("LICENSE", "LICENSE does not contain Apache-2.0 header text"))

    notice_path = repo_root / "NOTICE"
    if not notice_path.is_file():
        failures.append(("NOTICE", "missing NOTICE file at repository root"))
    else:
        try:
            text = notice_path.read_text(encoding="utf-8", errors="replace")
        except Exception as exc:
            failures.append(("NOTICE", f"error reading NOTICE: {exc}"))
        else:
            if "clutch" not in text or "Lemon4ksan" not in text:
                failures.append(("NOTICE", "NOTICE must reference clutch and Lemon4ksan"))

    return failures


def get_repo_files(repo_root: Path) -> list[Path]:
    """Retrieves tracked and untracked non-ignored files via git, or falls back to directory walk."""
    try:
        out = subprocess.check_output(
            ["git", "ls-files", "--cached", "--others", "--exclude-standard"],
            cwd=str(repo_root),
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        seen: set[Path] = set()
        files: list[Path] = []
        for line in out.splitlines():
            rel = line.strip()
            if not rel:
                continue
            path_obj = (repo_root / rel).resolve()
            if path_obj in seen or not path_obj.is_file():
                continue
            if is_ignored_path(path_obj, repo_root):
                continue
            seen.add(path_obj)
            files.append(path_obj)
        files.sort()
        return files
    except Exception:
        res: list[Path] = []
        for root, dirs, filenames in os.walk(repo_root):
            dirs[:] = sorted(d for d in dirs if not d.startswith(".") and d not in IGNORED_DIRS)
            for fn in sorted(filenames):
                p = (Path(root) / fn).resolve()
                if not is_ignored_path(p, repo_root):
                    res.append(p)
        return res


def has_license_header(file_path: Path, content: str, prefix: str) -> bool:
    """Checks whether the file already has a valid, properly placed SPDX and Copyright header."""
    lines = content.splitlines()
    if not lines:
        return False

    expected = [f"{prefix} {h}" for h in HEADER_LINES]
    n_hdr = len(expected)
    is_licensing_tool = file_path.name == "licensing.py"

    if lines[0].startswith("#!"):
        if len(lines) < 2 + n_hdr:
            return False
        if lines[1].strip() != "":
            return False
        for idx, exp in enumerate(expected):
            if lines[2 + idx].rstrip() != exp:
                return False
        if len(lines) > 2 + n_hdr and lines[2 + n_hdr].strip() != "":
            return False
        header_end = 2 + n_hdr
    else:
        if len(lines) < n_hdr:
            return False
        for idx, exp in enumerate(expected):
            if lines[idx].rstrip() != exp:
                return False
        if len(lines) > n_hdr and lines[n_hdr].strip() != "":
            return False
        header_end = n_hdr

    if not is_licensing_tool:
        for line in lines[header_end:]:
            if is_header_comment(line):
                return False

    return True


def format_file_content(content: str, prefix: str, newline: str) -> str:
    """Formats file content with canonical license header placement and clean spacing."""
    raw_lines = content.splitlines()
    shebang = ""
    if raw_lines and raw_lines[0].startswith("#!"):
        shebang = raw_lines[0]
        raw_lines = raw_lines[1:]

    filtered: list[str] = []
    i = 0
    n = len(raw_lines)
    while i < n:
        line = raw_lines[i]
        if is_header_comment(line):
            i += 1
            while i < n and is_header_comment(raw_lines[i]):
                i += 1
            if i < n and raw_lines[i].strip() == "":
                i += 1
            continue
        filtered.append(line)
        i += 1

    while filtered and filtered[0].strip() == "":
        filtered.pop(0)

    while filtered and filtered[-1].strip() == "":
        filtered.pop()

    header_block = [f"{prefix} {h}" for h in HEADER_LINES]

    result_lines: list[str] = []
    if shebang:
        result_lines.append(shebang)
        result_lines.append("")

    result_lines.extend(header_block)

    if filtered:
        result_lines.append("")
        result_lines.extend(filtered)

    return newline.join(result_lines) + newline


def detect_newline(content: str) -> str:
    """Detects primary newline style in file, defaulting to \\n."""
    crlf_count = content.count("\r\n")
    lf_count = content.count("\n") - crlf_count
    return "\r\n" if crlf_count > lf_count else "\n"


def process_file(file_path: Path, check_only: bool, dry_run: bool) -> tuple[bool, str]:
    """
    Processes a single file.
    Returns (ok, message).
    ok is False if header is missing or malformed in check_only mode.
    """
    ext = file_path.suffix.lower()
    prefix = COMMENT_STYLES.get(ext)
    if not prefix:
        return True, "skipped (unsupported extension)"

    try:
        with open(file_path, encoding="utf-8", errors="replace") as f:
            content = f.read()
    except Exception as exc:
        return False, f"error reading file: {exc}"

    if has_license_header(file_path, content, prefix):
        return True, "already licensed"

    if check_only:
        return False, "missing or malformed license header"

    newline = detect_newline(content)
    new_content = format_file_content(content, prefix, newline)

    if dry_run:
        return True, "would update license header"

    try:
        with open(file_path, "w", encoding="utf-8", newline="") as f:
            f.write(new_content)
        return True, "updated license header"
    except Exception as exc:
        return False, f"error writing file: {exc}"


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Verify LICENSE, NOTICE, and SPDX license headers across clutch."
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Check LICENSE, NOTICE, and headers without modifying files (returns 1 on violation).",
    )
    parser.add_argument(
        "--fix",
        action="store_true",
        help="Apply or fix license headers across target files (default behavior).",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Preview file modifications without writing to disk.",
    )
    parser.add_argument("--verbose", "-v", action="store_true", help="Show all files scanned.")
    parser.add_argument(
        "--ext",
        action="append",
        help="Filter by specific extension (e.g. --ext .goose). Can be specified multiple times.",
    )
    parser.add_argument(
        "paths",
        nargs="*",
        help="Optional specific paths/files to process (default: all non-ignored repo files).",
    )

    args = parser.parse_args()
    repo_root = Path(__file__).resolve().parent.parent

    violation_count = 0
    if not args.paths:
        root_failures = verify_root_license_files(repo_root)
        for name, err in root_failures:
            violation_count += 1
            print(f"[FAIL] {name}: {err}")
        if args.verbose and not root_failures:
            print("[OK]   LICENSE: Apache-2.0 verified")
            print("[OK]   NOTICE: clutch attribution verified")

    target_files: list[Path] = []
    if args.paths:
        for p in args.paths:
            path_obj = Path(p).resolve()
            if path_obj.is_file():
                target_files.append(path_obj)
            elif path_obj.is_dir():
                for root, dirs, filenames in os.walk(path_obj):
                    dirs[:] = sorted(d for d in dirs if d not in IGNORED_DIRS)
                    for fn in sorted(filenames):
                        target_files.append((Path(root) / fn).resolve())
    else:
        target_files = get_repo_files(repo_root)

    allowed_exts = {e.lower() for e in args.ext} if args.ext else None

    processed_count = 0
    updated_count = 0
    already_licensed_count = 0
    skipped_count = 0

    for file_path in target_files:
        ext = file_path.suffix.lower()
        if ext not in COMMENT_STYLES:
            skipped_count += 1
            continue

        if allowed_exts and ext not in allowed_exts:
            skipped_count += 1
            continue

        processed_count += 1
        ok, msg = process_file(file_path, check_only=args.check, dry_run=args.dry_run)

        rel_path = (
            file_path.relative_to(repo_root) if file_path.is_relative_to(repo_root) else file_path
        )

        if not ok:
            violation_count += 1
            print(f"[FAIL] {rel_path}: {msg}")
        elif msg == "already licensed":
            already_licensed_count += 1
            if args.verbose:
                print(f"[OK]   {rel_path}: {msg}")
        elif "updated" in msg or "would update" in msg:
            updated_count += 1
            print(f"[APPLY] {rel_path}: {msg}")
        elif args.verbose:
            print(f"[SKIP] {rel_path}: {msg}")

    print("\n" + "=" * 60)
    print(" clutch Licensing Tool Summary")
    print("=" * 60)
    print(f" Total files examined : {processed_count}")
    print(f" Already licensed     : {already_licensed_count}")
    print(f" Updated / Added      : {updated_count}")
    print(f" Violations           : {violation_count}")
    print(f" Skipped non-source   : {skipped_count}")
    print("=" * 60)

    if args.check and violation_count > 0:
        print(f"\nERROR: {violation_count} license check violation(s) found.")
        return 1

    return 0


if __name__ == "__main__":
    sys.exit(main())
