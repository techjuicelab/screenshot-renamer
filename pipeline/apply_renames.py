#!/usr/bin/env python3
"""Apply a screenshot rename manifest with a complete rollback journal."""

from __future__ import annotations

import argparse
import csv
import json
import os
import sys
import time
import unicodedata
from datetime import datetime
from pathlib import Path


SCHEMA_VERSION = 1


def now_text() -> str:
    return datetime.now().astimezone().isoformat(timespec="seconds")


def atomic_json_write(path: Path, document: dict) -> None:
    temporary = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    try:
        with temporary.open("w", encoding="utf-8") as handle:
            json.dump(document, handle, ensure_ascii=False, indent=2)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, path)
    finally:
        if temporary.exists():
            temporary.unlink()


def latest_manifest_rows(manifest: Path) -> list[dict]:
    latest: dict[str, dict] = {}
    with manifest.open("r", encoding="utf-8") as handle:
        for line_number, line in enumerate(handle, start=1):
            if not line.strip():
                continue
            try:
                row = json.loads(line)
            except json.JSONDecodeError as error:
                raise RuntimeError(
                    f"변경 예정표 {line_number}번째 줄이 손상되었습니다: {error}"
                ) from error
            source = row.get("source")
            if not source:
                raise RuntimeError(
                    f"변경 예정표 {line_number}번째 줄에 원본 경로가 없습니다."
                )
            latest[source] = row
    return sorted(latest.values(), key=lambda row: row["source"])


def collision_key(name: str) -> str:
    return unicodedata.normalize("NFD", name).casefold()


def completed_original_paths(journal_dir: Path) -> set[str]:
    completed: set[str] = set()
    for journal in journal_dir.glob("rename-rollback-*.json"):
        with journal.open("r", encoding="utf-8") as handle:
            document = json.load(handle)
        if document.get("status") != "completed":
            continue
        completed.update(
            entry["original_path"] for entry in document.get("entries", [])
        )
    return completed


def build_entries(
    root: Path,
    manifest: Path,
    already_applied: set[str] | None = None,
) -> list[dict]:
    problems: list[str] = []
    entries: list[dict] = []
    destinations: dict[str, str] = {}
    already_applied = already_applied or set()

    for index, row in enumerate(latest_manifest_rows(manifest), start=1):
        source = Path(row["source"])
        if str(source) in already_applied:
            continue
        # An explicit "leave this one alone" from the review screen. Kept
        # distinct from a missing name, which is a fault worth stopping the
        # whole batch over.
        if row.get("skip"):
            continue
        proposed = row.get("suggested_name", "")
        if row.get("error"):
            problems.append(f"{source.name}: 분석 오류가 남아 있습니다.")
            continue
        if not proposed:
            problems.append(f"{source.name}: 변경할 이름이 없습니다.")
            continue
        if Path(proposed).name != proposed or proposed in {".", ".."}:
            problems.append(f"{source.name}: 안전하지 않은 변경명입니다: {proposed}")
            continue
        filesystem_bytes = len(
            unicodedata.normalize("NFD", proposed).encode("utf-8")
        )
        if filesystem_bytes > 255:
            problems.append(
                f"{source.name}: macOS 내부 표기 기준 변경명이 "
                f"255바이트를 넘습니다({filesystem_bytes}바이트)."
            )
            continue
        try:
            source_parent = source.parent.resolve(strict=True)
        except FileNotFoundError:
            problems.append(f"{source.name}: 원본 폴더를 찾을 수 없습니다.")
            continue
        if source_parent != root:
            problems.append(f"{source}: 대상 폴더 밖의 경로입니다.")
            continue
        if not source.exists():
            # Skipped, not a problem. A source that is gone cannot be renamed
            # and cannot be damaged, so failing the whole batch over it means
            # one screenshot deleted from Finder blocks every other rename.
            continue

        expected_size = row.get("source_size")
        if expected_size is not None and source.stat().st_size != int(expected_size):
            problems.append(f"{source.name}: 분석 후 파일 크기가 변경되었습니다.")
            continue

        destination = root / proposed
        if destination.exists() and destination != source:
            problems.append(f"{source.name}: 변경할 이름이 이미 존재합니다: {proposed}")
            continue

        key = collision_key(proposed)
        if key in destinations and destinations[key] != str(source):
            problems.append(
                f"{source.name}: 다른 항목과 대소문자 또는 Unicode 기준 이름이 충돌합니다: "
                f"{proposed}"
            )
            continue
        destinations[key] = str(source)
        entries.append(
            {
                "index": index,
                "original_name": source.name,
                "renamed_name": proposed,
                "original_path": str(source),
                "renamed_path": str(destination),
                "review_required": bool(row.get("review_required", True)),
                "confidence": row.get("confidence"),
            }
        )

    if problems:
        preview = "\n".join(f"- {problem}" for problem in problems[:30])
        remainder = len(problems) - min(len(problems), 30)
        if remainder:
            preview += f"\n- 그 외 {remainder}개"
        raise RuntimeError(f"사전 검사에서 {len(problems)}개 문제가 발견되었습니다.\n{preview}")
    return entries


def unique_journal_path(directory: Path) -> Path:
    timestamp = datetime.now().astimezone().strftime("%Y%m%d-%H%M%S")
    base = directory / f"rename-rollback-{timestamp}.json"
    if not base.exists():
        return base
    for number in range(2, 1000):
        candidate = directory / f"rename-rollback-{timestamp}-{number:02d}.json"
        if not candidate.exists():
            return candidate
    raise RuntimeError("새 롤백 기록 파일명을 만들 수 없습니다.")


def write_mapping_csv(path: Path, entries: list[dict]) -> None:
    with path.open("w", encoding="utf-8-sig", newline="") as handle:
        writer = csv.DictWriter(
            handle,
            fieldnames=["순번", "원래이름", "변경된이름", "검토표시", "신뢰도"],
        )
        writer.writeheader()
        for entry in entries:
            writer.writerow(
                {
                    "순번": entry["index"],
                    "원래이름": entry["original_name"],
                    "변경된이름": entry["renamed_name"],
                    "검토표시": "예" if entry["review_required"] else "아니오",
                    "신뢰도": entry["confidence"],
                }
            )
        handle.flush()
        os.fsync(handle.fileno())


def append_event(handle: object, event: dict, *, sync: bool = False) -> None:
    handle.write(json.dumps(event, ensure_ascii=False) + "\n")
    handle.flush()
    if sync:
        os.fsync(handle.fileno())


def progress(index: int, total: int, started: float, verb: str) -> None:
    elapsed = max(time.monotonic() - started, 0.001)
    eta = elapsed / index * (total - index)
    percentage = index / total * 100 if total else 100.0
    print(
        f"[{index:,}/{total:,}] {percentage:6.2f}% {verb} | "
        f"남은 시간 약 {eta:.1f}초",
        flush=True,
    )


def preflight(root: Path, manifest: Path, journal_dir: Path) -> int:
    """Report what `apply --execute` would do, without touching anything.

    `build_entries` already performs every check that matters — missing
    sources, unsafe names, byte-length limits, destinations that already exist,
    case- and Unicode-insensitive collisions — and raises with the full list if
    any fail. Running it and stopping is therefore a complete rehearsal.

    This exists because the app has always had a "pre-flight" button, and
    without a mode to call it simply exited with "실제 작업에는 --execute 옵션이
    필요합니다": the one button whose whole promise was *checking before
    committing* did no checking at all.
    """
    entries = build_entries(root, manifest, completed_original_paths(journal_dir))
    if not entries:
        print("변경할 스크린샷이 없습니다.", flush=True)
        return 0

    review_count = sum(entry["review_required"] for entry in entries)
    skipped = sum(1 for row in latest_manifest_rows(manifest) if row.get("skip"))

    print(f"사전 검사 통과: 문제 없음", flush=True)
    print(f"변경 예정 {len(entries):,}개 (검토 표시 포함 {review_count:,}개)", flush=True)
    if skipped:
        print(f"제외됨 {skipped:,}개", flush=True)
    print("", flush=True)
    print("변경 예시:", flush=True)
    for entry in entries[:5]:
        print(f"  {entry['original_name']}", flush=True)
        print(f"    -> {entry['renamed_name']}", flush=True)
    if len(entries) > 5:
        print(f"  그 외 {len(entries) - 5:,}개", flush=True)
    return 0


def apply_manifest(root: Path, manifest: Path, journal_dir: Path) -> int:
    entries = build_entries(
        root,
        manifest,
        completed_original_paths(journal_dir),
    )
    if not entries:
        print("새로 변경할 스크린샷이 없습니다.", flush=True)
        return 0
    review_count = sum(entry["review_required"] for entry in entries)
    journal_dir.mkdir(parents=True, exist_ok=True)
    journal = unique_journal_path(journal_dir)
    events = journal.with_suffix(".events.jsonl")
    mapping_csv = journal.with_suffix(".csv")
    document = {
        "schema_version": SCHEMA_VERSION,
        "status": "prepared",
        "created_at": now_text(),
        "completed_at": None,
        "root": str(root),
        "manifest": str(manifest),
        "total": len(entries),
        "review_required": review_count,
        "events": str(events),
        "mapping_csv": str(mapping_csv),
        "entries": entries,
    }

    atomic_json_write(journal, document)
    write_mapping_csv(mapping_csv, entries)
    print(
        f"사전 검사 완료: {len(entries):,}개 "
        f"(검토 표시 포함 {review_count:,}개)",
        flush=True,
    )
    print(f"롤백 기록: {journal}", flush=True)

    applied: list[dict] = []
    started = time.monotonic()
    try:
        with events.open("a", encoding="utf-8") as event_handle:
            append_event(
                event_handle,
                {"type": "batch_started", "at": now_text(), "total": len(entries)},
                sync=True,
            )
            for index, entry in enumerate(entries, start=1):
                source = Path(entry["original_path"])
                destination = Path(entry["renamed_path"])
                os.rename(source, destination)
                applied.append(entry)
                append_event(
                    event_handle,
                    {
                        "type": "rename_applied",
                        "at": now_text(),
                        "index": index,
                        "original_name": entry["original_name"],
                        "renamed_name": entry["renamed_name"],
                    },
                    sync=index % 25 == 0,
                )
                if index == 1 or index % 25 == 0 or index == len(entries):
                    progress(index, len(entries), started, "이름 변경")

            append_event(
                event_handle,
                {"type": "batch_completed", "at": now_text(), "total": len(entries)},
                sync=True,
            )
    except BaseException as error:
        rollback_errors: list[str] = []
        for entry in reversed(applied):
            original = Path(entry["original_path"])
            renamed = Path(entry["renamed_path"])
            try:
                if renamed.exists() and not original.exists():
                    os.rename(renamed, original)
            except OSError as rollback_error:
                rollback_errors.append(
                    f"{entry['renamed_name']}: {type(rollback_error).__name__}: "
                    f"{rollback_error}"
                )
        document["status"] = (
            "rollback_incomplete" if rollback_errors else "rolled_back_after_failure"
        )
        document["failure_at"] = now_text()
        document["failure"] = f"{type(error).__name__}: {error}"
        document["rollback_errors"] = rollback_errors
        atomic_json_write(journal, document)
        raise RuntimeError(
            f"이름 변경 중 오류가 발생해 적용된 항목을 되돌렸습니다: {error}"
        ) from error

    document["status"] = "completed"
    document["completed_at"] = now_text()
    document["elapsed_seconds"] = round(time.monotonic() - started, 3)
    atomic_json_write(journal, document)
    print(
        f"완료: {len(entries):,}개 이름 변경 "
        f"({document['elapsed_seconds']:.1f}초)",
        flush=True,
    )
    print(f"되돌리기 기록: {journal}", flush=True)
    print(f"읽기용 변경 목록: {mapping_csv}", flush=True)
    return 0


def rollback_journal(journal: Path) -> int:
    with journal.open("r", encoding="utf-8") as handle:
        document = json.load(handle)
    if document.get("schema_version") != SCHEMA_VERSION:
        raise RuntimeError("지원하지 않는 롤백 기록 형식입니다.")

    entries = document.get("entries", [])
    problems: list[str] = []
    to_restore: list[dict] = []
    for entry in reversed(entries):
        original = Path(entry["original_path"])
        renamed = Path(entry["renamed_path"])
        original_exists = original.exists()
        renamed_exists = renamed.exists()
        if renamed_exists and not original_exists:
            to_restore.append(entry)
        elif original_exists and not renamed_exists:
            continue
        elif original_exists and renamed_exists:
            problems.append(
                f"{entry['original_name']}: 원래 이름과 변경된 이름이 모두 존재합니다."
            )
        else:
            problems.append(
                f"{entry['original_name']}: 원래 이름과 변경된 이름이 모두 없습니다."
            )
    if problems:
        preview = "\n".join(f"- {problem}" for problem in problems[:30])
        raise RuntimeError(
            f"되돌리기 사전 검사에서 {len(problems)}개 문제가 발견되었습니다.\n{preview}"
        )

    # Leave "completed" before touching anything. `completed_original_paths`
    # treats a completed journal as proof those screenshots are already renamed
    # and excludes them from every future apply — so a rollback that dies
    # halfway would strand the files it just restored: back under their original
    # names, yet permanently ineligible for renaming. Any status other than
    # "completed" releases them, which is the safe direction to fail in.
    document["status"] = "rolling_back"
    document["rollback_started_at"] = now_text()
    atomic_json_write(journal, document)

    started = time.monotonic()
    restored = 0
    try:
        for index, entry in enumerate(to_restore, start=1):
            os.rename(entry["renamed_path"], entry["original_path"])
            restored = index
            if index == 1 or index % 25 == 0 or index == len(to_restore):
                progress(index, len(to_restore), started, "원래 이름 복원")
    except BaseException:
        document["status"] = "rollback_incomplete"
        document["restored_count"] = restored
        document["rollback_elapsed_seconds"] = round(time.monotonic() - started, 3)
        atomic_json_write(journal, document)
        print(
            f"되돌리기가 중단됐습니다: {restored:,}/{len(to_restore):,}개만 복원했습니다. "
            "다시 실행하면 남은 항목을 이어서 복원합니다.",
            file=sys.stderr,
            flush=True,
        )
        raise

    document["status"] = "rolled_back"
    document["rolled_back_at"] = now_text()
    document["restored_count"] = restored
    document["rollback_elapsed_seconds"] = round(time.monotonic() - started, 3)
    atomic_json_write(journal, document)
    print(f"완료: {len(to_restore):,}개를 원래 이름으로 복원했습니다.", flush=True)
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    subparsers = parser.add_subparsers(dest="command", required=True)

    apply_parser = subparsers.add_parser("apply")
    apply_parser.add_argument("--root", type=Path, required=True)
    apply_parser.add_argument("--manifest", type=Path, required=True)
    apply_parser.add_argument("--journal-dir", type=Path, required=True)
    apply_parser.add_argument("--execute", action="store_true")
    apply_parser.add_argument("--dry-run", action="store_true")

    rollback_parser = subparsers.add_parser("rollback")
    rollback_parser.add_argument("--journal", type=Path, required=True)
    rollback_parser.add_argument("--execute", action="store_true")
    args = parser.parse_args()

    if args.command == "apply" and getattr(args, "dry_run", False):
        return preflight(
            args.root.resolve(strict=True),
            args.manifest.resolve(strict=True),
            args.journal_dir.resolve(strict=True),
        )
    if not args.execute:
        raise SystemExit("실제 작업에는 --execute 또는 --dry-run 옵션이 필요합니다.")
    if args.command == "apply":
        return apply_manifest(
            args.root.resolve(strict=True),
            args.manifest.resolve(strict=True),
            args.journal_dir.resolve(strict=True),
        )
    return rollback_journal(args.journal.resolve(strict=True))


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        print("\n사용자가 작업을 중단했습니다.", file=sys.stderr)
        raise SystemExit(130)
    except Exception as error:
        print(f"오류: {error}", file=sys.stderr)
        raise SystemExit(1)
