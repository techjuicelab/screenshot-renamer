#!/usr/bin/env python3
"""Build a resumable dry-run manifest for macOS auto-named screenshots."""

from __future__ import annotations

import argparse
import atexit
import csv
import fcntl
import json
import os
import signal
import sys
import tempfile
import time
import traceback
from datetime import datetime
from pathlib import Path

import sample_qwen as engine


PIPELINE_VERSION = 4


class Reporter:
    """Print progress and preserve a timestamped diagnostic log."""

    def __init__(self, log_path: Path | None) -> None:
        self.log_path = log_path
        self.log_warning_shown = False
        if self.log_path is not None:
            self.log_path.parent.mkdir(parents=True, exist_ok=True)

    def __call__(self, message: str, *, error: bool = False) -> None:
        print(message, file=sys.stderr if error else sys.stdout, flush=True)
        if self.log_path is None:
            return
        timestamp = datetime.now().astimezone().isoformat(timespec="seconds")
        try:
            with self.log_path.open("a", encoding="utf-8") as handle:
                for line in message.splitlines() or [""]:
                    handle.write(f"{timestamp} {line}\n")
                handle.flush()
        except OSError as log_error:
            if not self.log_warning_shown:
                print(
                    f"진단 로그를 저장하지 못했습니다: {log_error}",
                    file=sys.stderr,
                    flush=True,
                )
                self.log_warning_shown = True


def discover(root: Path) -> list[Path]:
    supported = {".png", ".jpg", ".jpeg", ".heic", ".webp", ".tif", ".tiff"}
    found: list[tuple[str, Path]] = []
    for path in root.iterdir():
        if not path.is_file() or path.suffix.lower() not in supported:
            continue
        try:
            timestamp = engine.timestamp_from_name(path)
        except ValueError:
            continue
        found.append((timestamp, path))
    return [path for _, path in sorted(found, key=lambda item: (item[0], item[1].name))]


def read_latest(jsonl_path: Path) -> dict[str, dict]:
    latest: dict[str, dict] = {}
    if not jsonl_path.exists():
        return latest
    with jsonl_path.open("r", encoding="utf-8") as handle:
        for line_number, line in enumerate(handle, start=1):
            if not line.strip():
                continue
            try:
                row = json.loads(line)
            except json.JSONDecodeError:
                # A forced shutdown can leave one partial append. Reprocessing the
                # missing source is safer than making the whole batch unstartable.
                continue
            latest[row["source"]] = row
    return latest


def reusable_completed_result(row: dict) -> bool:
    # An excluded screenshot is finished work by definition — someone looked at
    # it and said "leave this one alone". Re-analyzing it would append a fresh
    # row after the exclusion, and since the last row wins, the exclusion would
    # vanish and the file would be renamed. Terminal, before any other test.
    if row.get("skip"):
        return True
    summary = row.get("summary", "")
    if row.get("pipeline_version") == PIPELINE_VERSION:
        return bool(row.get("suggested_name") and not row.get("error"))
    if row.get("pipeline_version") == 2:
        return bool(
            row.get("suggested_name")
            and not row.get("error")
            and not engine.is_incomplete_summary(summary)
            and not engine.is_truncated_prefix(row.get("raw_summary", ""), summary)
        )
    return bool(
        row.get("suggested_name")
        and not row.get("error")
        and not row.get("warnings")
        and not engine.is_incomplete_summary(summary)
        and not engine.is_too_generic(summary)
    )


def quality_score(result: dict) -> float:
    if "error" in result:
        return -100.0
    score = float(result.get("confidence", 0)) * 4
    if not result.get("review_required", True):
        score += 3
    score -= len(result.get("warnings", [])) * 0.75
    useful = [token for token in result.get("summary", "").split("_") if len(token) > 1]
    score += min(len(useful), 5) * 0.15
    return score


LENGTH_TRUNCATION_MARKER = "초과 제안을"


def is_length_truncation(warning: str) -> bool:
    """A warning that says only 'the name was too long, so it was shortened'."""
    return LENGTH_TRUNCATION_MARKER in warning


def needs_retry(result: dict) -> bool:
    """Should this image be read a second time, at its original resolution?

    A retry helps when the model missed something that was on the screen: a
    vague name, a phrase that trails off, a suspected secret. It cannot help
    when the name was merely too long. Length is the model writing too much,
    and the retry hands it *more* pixels, not fewer — and `clean_summary` has
    already produced a valid shortened name by the time we get here.

    Measured over 1,624 screenshots: 218 retries were triggered by a length
    truncation alone. 158 of them (72%) overflowed again on the second pass,
    and the names that did change were about as often worse as better. They
    cost 80 minutes of a 9.7 hour run.

    The row still carries the warning and still shows up as needing review —
    only the second inference is skipped.
    """
    if "error" in result:
        return True

    warnings = result.get("warnings", [])
    rereadable = [w for w in warnings if not is_length_truncation(w)]
    if rereadable:
        return True
    if float(result.get("confidence", 0)) < 0.82:
        return True
    if not result.get("review_required", True):
        return False
    # The engine also raises `review_required` whenever any warning exists, so
    # a length-only truncation arrives here with nothing new to say. A bare
    # `review_required` with no warnings behind it is the model's own doubt,
    # which a closer look can genuinely resolve.
    return not warnings


def run_engine(
    model: str,
    source: Path,
    temp_dir: Path,
    max_dimension: int | None,
    guidance: str | None = None,
    report: Reporter | None = None,
) -> dict:
    last_error: Exception | None = None
    for attempt in range(1, 4):
        try:
            return engine.process(model, source, temp_dir, max_dimension, guidance)
        except Exception as error:  # A failed image must not stop a multi-hour run.
            last_error = error
            if report is not None:
                report(
                    f"분석 재시도 {attempt}/3: {source.name} | "
                    f"{type(error).__name__}: {error}",
                    error=True,
                )
            if attempt < 3:
                time.sleep(2**attempt)
    assert last_error is not None
    return {
        "source": str(source),
        "error": f"{type(last_error).__name__}: {last_error}",
        "review_required": True,
    }


def analyze(
    model: str,
    source: Path,
    temp_dir: Path,
    max_dimension: int,
    report: Reporter | None = None,
) -> dict:
    first = run_engine(model, source, temp_dir, max_dimension, report=report)
    attempts = [
        {
            "summary": first.get("summary"),
            "confidence": first.get("confidence"),
            "review_required": first.get("review_required", True),
            "warnings": first.get("warnings", []),
            "wall_seconds": first.get("wall_seconds"),
            "analysis_max_dimension": first.get("analysis_max_dimension"),
            "error": first.get("error"),
        }
    ]
    candidates = [first]

    if needs_retry(first):
        issue = "; ".join(first.get("warnings", [])) or "낮은 신뢰도 또는 불명확한 제목"
        previous = first.get("raw_summary") or first.get("summary") or "생성 실패"
        guidance = (
            f"이전 제안은 '{previous}'이고 문제는 '{issue}'입니다. "
            "화면의 고유한 제품명, 기능, 작업 또는 오류 상태를 더 구체적으로 찾아 "
            "46자 이내의 완결된 제목을 만드세요. 실제 개인정보 값은 넣지 마세요."
        )
        second = run_engine(model, source, temp_dir, None, guidance, report)
        attempts.append(
            {
                "summary": second.get("summary"),
                "confidence": second.get("confidence"),
                "review_required": second.get("review_required", True),
                "warnings": second.get("warnings", []),
                "wall_seconds": second.get("wall_seconds"),
                "analysis_max_dimension": second.get("analysis_max_dimension"),
                "error": second.get("error"),
            }
        )
        candidates.append(second)

    chosen = max(candidates, key=quality_score).copy()
    chosen["attempts"] = attempts
    chosen["attempt_count"] = len(attempts)
    chosen["review_required"] = bool(chosen.get("review_required", True))
    chosen["model"] = model
    chosen["pipeline_version"] = PIPELINE_VERSION
    chosen["generated_at"] = datetime.now().astimezone().isoformat(timespec="seconds")
    stat = source.stat()
    chosen["source_size"] = stat.st_size
    chosen["source_mtime_ns"] = stat.st_mtime_ns
    return chosen


def ensure_unique_name(result: dict, reserved: set[str]) -> None:
    proposed = result.get("suggested_name")
    if not proposed:
        return
    if proposed not in reserved:
        reserved.add(proposed)
        return
    path = Path(proposed)
    for number in range(2, 1000):
        candidate = f"{path.stem}_{number:02d}{path.suffix}"
        if candidate not in reserved:
            result["collision_original_proposal"] = proposed
            result["suggested_name"] = candidate
            result.setdefault("warnings", []).append("같은 파일명 충돌을 순번으로 해결함")
            result["review_required"] = True
            reserved.add(candidate)
            return
    raise RuntimeError(f"파일명 충돌을 해결할 수 없습니다: {proposed}")


def write_csv(jsonl_path: Path, csv_path: Path) -> None:
    rows = list(read_latest(jsonl_path).values())
    rows.sort(key=lambda row: row["source"])
    temporary_path = csv_path.with_name(f".{csv_path.name}.{os.getpid()}.tmp")
    try:
        handle = temporary_path.open("w", encoding="utf-8-sig", newline="")
        with handle:
            fieldnames = [
                "원본파일",
                "변경후파일",
                "신뢰도",
                "검토필요",
                "분류",
                "개인정보종류",
                "분석근거",
                "경고",
                "분석횟수",
                "처리초",
                "오류",
            ]
            writer = csv.DictWriter(handle, fieldnames=fieldnames)
            writer.writeheader()
            for row in rows:
                total_seconds = sum(
                    float(attempt.get("wall_seconds") or 0) for attempt in row.get("attempts", [])
                )
                writer.writerow(
                    {
                        "원본파일": Path(row["source"]).name,
                        "변경후파일": row.get("suggested_name", ""),
                        "신뢰도": row.get("confidence", ""),
                        "검토필요": "예" if row.get("review_required", True) else "아니오",
                        "분류": row.get("category", ""),
                        "개인정보종류": "; ".join(row.get("privacy_categories", [])),
                        "분석근거": row.get("rationale", ""),
                        "경고": "; ".join(row.get("warnings", [])),
                        "분석횟수": row.get("attempt_count", 0),
                        "처리초": round(total_seconds, 3),
                        "오류": row.get("error", ""),
                    }
                )
        os.replace(temporary_path, csv_path)
    finally:
        if temporary_path.exists():
            temporary_path.unlink()


def error_result(source: Path, error: Exception) -> dict:
    return {
        "source": str(source),
        "error": f"{type(error).__name__}: {error}",
        "review_required": True,
        "pipeline_version": PIPELINE_VERSION,
        "generated_at": datetime.now().astimezone().isoformat(timespec="seconds"),
        "attempts": [],
        "attempt_count": 0,
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=Path, default=Path.cwd())
    parser.add_argument("--model", default="qwen3.5:9b")
    parser.add_argument("--max-dimension", type=int, default=2000)
    parser.add_argument("--jsonl", type=Path, required=True)
    parser.add_argument("--csv", type=Path, required=True)
    parser.add_argument("--log", type=Path)
    parser.add_argument("--limit", type=int)
    args = parser.parse_args()

    report = Reporter(args.log.resolve() if args.log else None)

    def handle_termination(signum: int, _frame: object) -> None:
        signal_name = signal.Signals(signum).name
        report(
            f"종료 신호를 받아 실행을 멈춥니다: {signal_name} ({signum})",
            error=True,
        )
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGTERM, handle_termination)
    signal.signal(signal.SIGHUP, handle_termination)

    root = args.root.resolve()
    jsonl_path = args.jsonl.resolve()
    csv_path = args.csv.resolve()
    jsonl_path.parent.mkdir(parents=True, exist_ok=True)
    csv_path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = jsonl_path.with_suffix(jsonl_path.suffix + ".lock")

    # The review table is rewritten every ten items and once at the end, so
    # stopping in between left up to nine finished analyses in the manifest but
    # missing from the CSV — and the app reads the CSV, so a rename could apply
    # names the review screen had never shown. Registered rather than wrapped in
    # try/finally so it also covers the SIGTERM and SIGHUP handlers, which raise
    # SystemExit from arbitrary points inside the loop. Rewriting from the
    # manifest is idempotent, so running on the normal path too costs nothing.
    def flush_review_table() -> None:
        try:
            write_csv(jsonl_path, csv_path)
        except OSError as error:
            report(f"검토표를 저장하지 못했습니다: {error}", error=True)

    atexit.register(flush_review_table)

    with lock_path.open("w", encoding="utf-8") as lock_handle:
        try:
            fcntl.flock(lock_handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit(f"이미 같은 dry-run 작업이 실행 중입니다: {lock_path}")

        images = discover(root)
        if args.limit is not None:
            images = images[: args.limit]
        latest = read_latest(jsonl_path)
        completed = {
            source for source, row in latest.items() if reusable_completed_result(row)
        }
        pending = [path for path in images if str(path) not in completed]
        reserved = {path.name for path in root.iterdir() if path.is_file()}
        reserved.update(
            latest[source]["suggested_name"]
            for source in completed
            if latest[source].get("suggested_name")
        )
        report(
            f"대상 {len(images)}개 / 완료 {len(images) - len(pending)}개 / "
            f"남음 {len(pending)}개"
        )

        run_started = time.monotonic()
        item_errors = 0
        with tempfile.TemporaryDirectory(prefix="screenshot-renamer-bulk-") as temp_name:
            temp_dir = Path(temp_name)
            for index, source in enumerate(pending, start=1):
                item_started = time.monotonic()
                report(f"[{index}/{len(pending)}] 분석 시작: {source.name}")
                try:
                    result = analyze(
                        args.model,
                        source,
                        temp_dir,
                        args.max_dimension,
                        report,
                    )
                    ensure_unique_name(result, reserved)
                except Exception as error:
                    result = error_result(source, error)
                    report(
                        f"항목 처리 오류로 건너뜁니다: {source.name} | "
                        f"{type(error).__name__}: {error}",
                        error=True,
                    )
                if result.get("error"):
                    item_errors += 1
                with jsonl_path.open("a", encoding="utf-8") as handle:
                    handle.write(json.dumps(result, ensure_ascii=False) + "\n")
                    handle.flush()
                    os.fsync(handle.fileno())

                elapsed = time.monotonic() - run_started
                average = elapsed / index
                eta_seconds = average * (len(pending) - index)
                status = "검토" if result.get("review_required", True) else "통과"
                if result.get("error"):
                    status = "오류"
                report(
                    f"[{index}/{len(pending)}] {status} {source.name} -> "
                    f"{result.get('suggested_name', result.get('error'))} | "
                    f"{time.monotonic() - item_started:.1f}초 | ETA {eta_seconds / 3600:.2f}시간"
                )
                if index % 10 == 0:
                    try:
                        write_csv(jsonl_path, csv_path)
                    except OSError as error:
                        report(f"검토표 저장 재시도 예정: {error}", error=True)

        write_csv(jsonl_path, csv_path)
        report(f"완료: {jsonl_path}")
        report(f"검토표: {csv_path}")
        if item_errors:
            report(
                f"이번 실행에서 {item_errors}개 오류가 있어 자동 재개가 필요합니다.",
                error=True,
            )
            return 2
    return 0


if __name__ == "__main__":
    try:
        exit_code = main()
    except KeyboardInterrupt:
        print("사용자가 작업을 중단했습니다.", file=sys.stderr, flush=True)
        raise SystemExit(130)
    except Exception as error:
        log_argument: Path | None = None
        if "--log" in sys.argv:
            try:
                log_argument = Path(sys.argv[sys.argv.index("--log") + 1]).resolve()
            except (IndexError, OSError):
                pass
        reporter = Reporter(log_argument)
        reporter(
            f"치명적 오류로 실행이 종료되었습니다: {type(error).__name__}: {error}\n"
            f"{traceback.format_exc()}",
            error=True,
        )
        raise SystemExit(1)
    raise SystemExit(exit_code)
