#!/usr/bin/env python3
"""Generate rename proposals without modifying the source screenshots."""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import subprocess
import tempfile
import time
import unicodedata
import urllib.request
from datetime import datetime
from pathlib import Path


MAX_SUMMARY_LENGTH = 46
MAX_SUMMARY_NFD_BYTES = 220


SYSTEM_PROMPT = """당신은 개인용 스크린샷을 나중에 쉽게 검색할 수 있도록 파일명을 만드는 전문가입니다.
이미지 전체를 보고 사용자가 왜 보관했을지 추론하되, 화면에 없는 사실은 만들지 마세요.

규칙:
1. summary는 이미지의 핵심 내용을 나타내는 파일명용 요약입니다. 34~42자 안팎을 목표로 하고 절대 46자를 넘기지 마세요. 짧은 내용은 억지로 늘리지 마세요. 글자 수를 맞추기 위해 단어를 중간에서 자르지 말고, 완결된 명사구를 만드세요.
2. 설명은 한글로 쓰되 제품명, 앱 이름, 서비스명, 명령어, API, 프로그래밍 언어 등 고유한 기술 용어는 원문 영어를 유지하세요.
3. 의미 단위는 밑줄로 구분하세요. 공백, 슬래시, 콜론, 따옴표는 쓰지 마세요.
4. '스크린샷', '화면캡처', '파일', '이미지'처럼 검색에 도움이 안 되는 일반명은 summary에 쓰지 마세요.
5. 오류 화면이면 제품/기능/오류 또는 해결 목적이 드러나게 하세요. 설정 화면이면 제품/설정 항목이 드러나게 하세요.
5-1. Terminal이나 DevTools가 크게 보이면 단순히 웹페이지 내용만 설명하지 말고 현재 개발, 명령 실행, 오류 또는 디버깅 상태를 우선 반영하세요.
5-2. 앱 아이콘이 여러 개 보이면 '애플리케이션 목록'이라고만 하지 말고 운영체제와 눈에 띄는 앱 종류를 반영하세요.
5-3. 화면에 한글로 음역된 제품명이 보여도 공식 영문 제품명을 확실히 아는 경우에는 영어로 쓰세요. 예: 갤럭시 폴드 대신 Galaxy_Fold.
6. 사람 이름, 이메일 주소, 전화번호, 상세 주소, 계정 ID, 인증 코드, 비밀번호, API 키 등 실제 개인정보나 비밀 값은 summary에 넣지 마세요. 필요한 경우 '개인정보입력', '계정정보', '인증설정'처럼 종류만 표현하세요.
7. 잘 모르더라도 가장 가능성 높은 summary를 제안하고 confidence를 낮추며 review_required를 true로 설정하세요.
8. confidence는 이미지에서 summary가 직접 확인되는 정도를 0.0~1.0으로 평가하세요.
9. privacy_categories에는 실제 값을 쓰지 말고 발견된 개인정보의 종류만 한글로 쓰세요. 없으면 빈 배열입니다.
10. rationale은 제안 근거를 개인정보 값 없이 한글 한 문장으로 쓰세요.
"""

OUTPUT_SCHEMA = {
    "type": "object",
    "properties": {
        "summary": {"type": "string", "minLength": 2, "maxLength": 80},
        "category": {"type": "string"},
        "confidence": {"type": "number", "minimum": 0, "maximum": 1},
        "review_required": {"type": "boolean"},
        "privacy_categories": {"type": "array", "items": {"type": "string"}},
        "rationale": {"type": "string"},
    },
    "required": [
        "summary",
        "category",
        "confidence",
        "review_required",
        "privacy_categories",
        "rationale",
    ],
    "additionalProperties": False,
}

ENGLISH_NAME = re.compile(
    r"^Screenshot (?P<date>\d{4}-\d{2}-\d{2}) at "
    r"(?P<hour>\d{1,2})\.(?P<minute>\d{2})\.(?P<second>\d{2})\s*"
    r"(?P<ampm>AM|PM)",
    re.IGNORECASE,
)
KOREAN_NAME = re.compile(
    r"^스크린샷 (?P<date>\d{4}-\d{2}-\d{2}) "
    r"(?P<hour>\d{2})(?P<minute>\d{2})(?P<second>\d{2})"
)
REPEATED_SEPARATORS = re.compile(r"_+")
SENSITIVE_VALUE = re.compile(
    r"(?:[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}|\b\d{8,}\b|(?:sk|pk)-[A-Za-z0-9_-]{12,})"
)
GENERIC_COMPRESSION_TOKENS = {
    "macos",
    "application",
    "applications",
    "애플리케이션",
    "app",
    "앱",
    "page",
    "페이지",
    "screen",
    "화면",
    "window",
    "창",
    "menu",
    "메뉴",
    "service",
    "서비스",
    "기능",
    "관련",
    "소개",
}
INCOMPLETE_FINAL_TOKENS = {
    "및",
    "과",
    "와",
    "또는",
    "그리고",
    "성공적으로",
    "위한",
    "위해",
    "통해",
    "대한",
    "관련",
    "and",
    "or",
}


def timestamp_from_name(path: Path) -> str:
    name = unicodedata.normalize("NFC", path.name).replace("\u202f", " ").replace("\u00a0", " ")
    match = ENGLISH_NAME.match(name)
    if match:
        hour = int(match.group("hour"))
        if match.group("ampm").upper() == "PM" and hour != 12:
            hour += 12
        if match.group("ampm").upper() == "AM" and hour == 12:
            hour = 0
        value = f"{match.group('date')} {hour:02d}:{match.group('minute')}:{match.group('second')}"
        return datetime.strptime(value, "%Y-%m-%d %H:%M:%S").strftime("%Y%m%d-%H%M%S")

    match = KOREAN_NAME.match(name)
    if match:
        value = (
            f"{match.group('date')} {match.group('hour')}:"
            f"{match.group('minute')}:{match.group('second')}"
        )
        return datetime.strptime(value, "%Y-%m-%d %H:%M:%S").strftime("%Y%m%d-%H%M%S")
    raise ValueError(f"자동 저장명에서 촬영 시각을 읽을 수 없습니다: {path.name}")


def image_for_ollama(source: Path, temp_dir: Path, max_dimension: int | None) -> Path:
    if source.suffix.lower() != ".heic" and max_dimension is None:
        return source
    converted = temp_dir / f"{source.stem}.png"
    command = ["sips", "-s", "format", "png"]
    if max_dimension is not None:
        command.extend(["-Z", str(max_dimension)])
    command.extend([str(source), "--out", str(converted)])
    subprocess.run(
        command,
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
        timeout=180,
    )
    return converted


def ollama_url(path: str) -> str:
    """Honour OLLAMA_HOST, the way the rest of the Ollama ecosystem does.

    The app's Swift client already read this variable and the README already
    promised it worked, but the engine dialled 127.0.0.1:11434 unconditionally —
    so pointing at another machine or a non-default port silently analysed
    against the wrong daemon, or failed with a connection error the setting was
    supposed to prevent.
    """
    raw = (os.environ.get("OLLAMA_HOST") or "").strip()
    if not raw:
        base = "http://127.0.0.1:11434"
    elif raw.startswith(("http://", "https://")):
        base = raw
    else:
        base = f"http://{raw}"
    return f"{base.rstrip('/')}{path}"


def clean_summary(value: str) -> tuple[str, list[str]]:
    warnings: list[str] = []
    value = unicodedata.normalize("NFC", value).strip()
    if SENSITIVE_VALUE.search(value):
        warnings.append("제안명에 개인정보 또는 비밀 값으로 보이는 문자열이 있음")
    value = "".join(character if character.isalnum() or character in "._+-" else "_" for character in value)
    value = REPEATED_SEPARATORS.sub("_", value).strip("_.-")
    value = value.replace("MacOS", "macOS")
    value = re.sub(r"(^|_)(?:서비스|페이지|화면)에서_", r"\1", value)
    value = re.sub(
        r"(?i)(?:Preferences|Settings)_Plugins?",
        "Plugin설정",
        value,
    )
    value = re.sub(
        r"연결이_성공적으로_해제(?:되었습니다|되었음|됨)",
        "연결해제성공",
        value,
    )
    value = re.sub(
        r"연결이_성공적으로_완료(?:되었습니다|되었음|됨)",
        "연결성공",
        value,
    )
    tokens = value.split("_")
    normalized_tokens: list[str] = []
    for token in tokens:
        if len(token) > 3 and token.endswith("에서"):
            token = token[:-2]
        token = re.sub(r"(?<=[A-Za-z0-9)])(?:를|을|이|가|은|는)$", "", token)
        if len(token) > 3 and token.endswith("하는"):
            token = token[:-2]
        token = re.sub(
            r"(선택|발생|완료|표시|연결|해제|실행)(?:한|된)$",
            r"\1",
            token,
        )
        if token:
            normalized_tokens.append(token)
    value = "_".join(normalized_tokens)
    value = re.sub(
        r"_?(?:화면|페이지|상태|내용|모습)?(?:입니다|합니다|됩니다|있습니다|없습니다|보여줍니다)$",
        "",
        value,
    ).strip("_.-")
    if len(value) > MAX_SUMMARY_LENGTH:
        parts = value.split("_")
        compressed_parts = []
        for part in parts:
            lowered = part.lower()
            generic_with_particle = re.fullmatch(
                r"(?:서비스|페이지|화면|메뉴|애플리케이션)(?:에서|의|으로|를|을)?",
                part,
            )
            if lowered in GENERIC_COMPRESSION_TOKENS or generic_with_particle:
                continue
            compressed_parts.append(part)
        if len(compressed_parts) >= 2:
            compressed = "_".join(compressed_parts)
            if len(compressed) <= MAX_SUMMARY_LENGTH:
                warnings.append(
                    f"{MAX_SUMMARY_LENGTH}자 초과 제안을 일반어 제거로 의미 축약함"
                )
                value = compressed
            else:
                parts = compressed_parts
        if len(value) > MAX_SUMMARY_LENGTH:
            kept: list[str] = []
            for part in parts:
                candidate = "_".join([*kept, part])
                if len(candidate) > MAX_SUMMARY_LENGTH:
                    break
                kept.append(part)
            shortened = (
                "_".join(kept)
                if kept
                else value[:MAX_SUMMARY_LENGTH].rstrip("_.-")
            )
            while shortened.split("_")[-1].lower() in {"및", "과", "와", "또는", "and", "or"}:
                shortened = "_".join(shortened.split("_")[:-1])
            warnings.append(
                f"{MAX_SUMMARY_LENGTH}자 초과 제안을 {len(value)}자에서 "
                f"{MAX_SUMMARY_LENGTH}자 이하로 줄임"
            )
            value = shortened
    if not value:
        value = "내용확인필요"
        warnings.append("유효한 요약이 없어 대체 이름을 사용함")
    nfd_size = len(unicodedata.normalize("NFD", value).encode("utf-8"))
    if nfd_size > MAX_SUMMARY_NFD_BYTES:
        original_size = nfd_size
        parts = value.split("_")
        shortened_parts: list[str] = []
        for part in parts:
            candidate = "_".join([*shortened_parts, part])
            if (
                len(unicodedata.normalize("NFD", candidate).encode("utf-8"))
                > MAX_SUMMARY_NFD_BYTES
            ):
                break
            shortened_parts.append(part)
        shortened = "_".join(shortened_parts)
        if not shortened:
            characters: list[str] = []
            for character in value:
                candidate = "".join([*characters, character])
                if (
                    len(unicodedata.normalize("NFD", candidate).encode("utf-8"))
                    > MAX_SUMMARY_NFD_BYTES
                ):
                    break
                characters.append(character)
            shortened = "".join(characters).rstrip("_.-")
        value = shortened or "내용확인필요"
        warnings.append(
            f"macOS 파일시스템 호환을 위해 내부 표기 "
            f"{original_size}바이트 제목을 축약함"
        )
    if is_incomplete_summary(value):
        warnings.append("제안명이 조사를 포함한 미완성 표현으로 끝남")
    return value, warnings


def is_incomplete_summary(value: str) -> bool:
    if not value:
        return True
    final_token = value.rstrip("_.-").split("_")[-1].lower()
    if re.search(
        r"(?:입니다|합니다|됩니다|있습니다|없습니다|보여줍니다)$",
        final_token,
    ):
        return True
    if final_token in INCOMPLETE_FINAL_TOKENS:
        return True
    if re.search(
        r"(?:[A-Za-z0-9)][가-힣]*(?:를|을|이|가|은|는|에서|으로|로|와|과|의)|"
        r"[가-힣]{2,}(?:를|을|은|는|에서|으로|에게|부터|까지|보다|처럼|하고|하며|되어|위해|통해))$",
        final_token,
    ):
        return True
    return False


def summary_specificity_score(raw_value: str, candidate: str) -> float:
    def useful_tokens(value: str) -> set[str]:
        return {
            token.lower()
            for token in value.split("_")
            if token and token.lower() not in GENERIC_COMPRESSION_TOKENS
        }

    raw_tokens = useful_tokens(raw_value)
    candidate_tokens = useful_tokens(candidate)
    overlap = len(raw_tokens & candidate_tokens)
    generic_count = sum(
        token.lower() in GENERIC_COMPRESSION_TOKENS for token in candidate.split("_")
    )
    score = overlap * 2 + min(len(candidate_tokens), 6) * 0.25 - generic_count * 0.5
    raw_sanitized = REPEATED_SEPARATORS.sub(
        "_",
        "".join(
            character if character.isalnum() or character in "._+-" else "_"
            for character in unicodedata.normalize("NFC", raw_value)
        ),
    ).strip("_.-")
    if is_truncated_prefix(raw_sanitized, candidate):
        score -= 6
    if is_incomplete_summary(candidate):
        score -= 6
    return score


def is_truncated_prefix(raw_value: str, candidate: str) -> bool:
    raw_sanitized = REPEATED_SEPARATORS.sub(
        "_",
        "".join(
            character if character.isalnum() or character in "._+-" else "_"
            for character in unicodedata.normalize("NFC", raw_value)
        ),
    ).strip("_.-")
    candidate_sanitized = REPEATED_SEPARATORS.sub("_", candidate).strip("_.-")
    return raw_sanitized.startswith(candidate_sanitized) and len(raw_sanitized) > len(
        candidate_sanitized
    ) + 5


def is_too_generic(value: str) -> bool:
    collapsed = value.replace("_", "")
    if any(word in collapsed for word in ("스크린샷", "화면캡처", "내용확인필요")):
        return True
    generic_tokens = {
        "앱",
        "애플리케이션",
        "목록",
        "화면",
        "캡처",
        "파일",
        "이미지",
        "내용",
    }
    useful_tokens = [token for token in value.split("_") if token and token not in generic_tokens]
    return len(useful_tokens) < 2


def call_ollama(
    model: str, image_path: Path, guidance: str | None = None
) -> tuple[dict, dict]:
    encoded = base64.b64encode(image_path.read_bytes()).decode("ascii")
    user_content = "이 스크린샷의 검색하기 좋은 파일명 요약을 제안하세요."
    if guidance:
        user_content += f"\n\n이전 분석의 문제를 반드시 고쳐 다시 제안하세요: {guidance}"
    payload = {
        "model": model,
        "stream": False,
        "think": False,
        "format": OUTPUT_SCHEMA,
        "messages": [
            {"role": "system", "content": SYSTEM_PROMPT},
            {
                "role": "user",
                "content": user_content,
                "images": [encoded],
            },
        ],
        "options": {"temperature": 0, "seed": 42, "num_ctx": 8192},
        "keep_alive": "10m",
    }
    request = urllib.request.Request(
        ollama_url("/api/chat"),
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(request, timeout=600) as response:
        raw = json.load(response)
    content = json.loads(raw["message"]["content"])
    metrics = {
        "total_seconds": round(raw.get("total_duration", 0) / 1_000_000_000, 3),
        "load_seconds": round(raw.get("load_duration", 0) / 1_000_000_000, 3),
        "prompt_tokens": raw.get("prompt_eval_count"),
        "output_tokens": raw.get("eval_count"),
    }
    return content, metrics


def shorten_summary_with_ollama(
    model: str, raw_summary: str, rationale: str
) -> tuple[str, dict]:
    schema = {
        "type": "object",
        "properties": {
            "summary": {
                "type": "string",
                "minLength": 2,
                "maxLength": 80,
            }
        },
        "required": ["summary"],
        "additionalProperties": False,
    }
    prompt = f"""다음 스크린샷 파일명 요약을 {MAX_SUMMARY_LENGTH}자 이내의 완결된 명사구로 압축하세요.
고유한 제품명, 기능명, 오류나 작업 상태를 우선 보존하고 '화면', '애플리케이션', '페이지' 같은 일반어를 먼저 제거하세요.
제품명과 기술 용어는 공식 영어 철자와 대소문자를 유지하고 나머지는 한글로 쓰세요.
2~5개의 의미 단위만 사용하고, 원래 제안의 마지막에 있는 작업 상태나 오류를 빠뜨리지 마세요.
단어를 중간에서 자르지 마세요. 실제 개인정보 값은 넣지 마세요. 밑줄 외의 구두점과 공백은 쓰지 마세요.
예시: 'Audio_Switcher_Input_Switch_설정에서_Mac_Studio_Speakers를_선택한_상태'는 'Audio_Switcher_Mac_Studio_Speakers선택'으로 줄입니다.
예시: 'Ulanzi_Studio_Deck_Dock에서_U-Studio_widget를_편집하는_화면'은 'Ulanzi_Studio_Deck_U-Studio_widget편집'으로 줄입니다.

원래 제안: {raw_summary}
분석 근거: {rationale}
"""
    payload = {
        "model": model,
        "stream": False,
        "think": False,
        "format": schema,
        "messages": [{"role": "user", "content": prompt}],
        "options": {"temperature": 0, "seed": 42, "num_ctx": 2048},
        "keep_alive": "10m",
    }
    request = urllib.request.Request(
        ollama_url("/api/chat"),
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(request, timeout=300) as response:
        raw = json.load(response)
    content = json.loads(raw["message"]["content"])
    metrics = {
        "total_seconds": round(raw.get("total_duration", 0) / 1_000_000_000, 3),
        "prompt_tokens": raw.get("prompt_eval_count"),
        "output_tokens": raw.get("eval_count"),
    }
    return content["summary"], metrics


def process(
    model: str,
    source: Path,
    temp_dir: Path,
    max_dimension: int | None,
    guidance: str | None = None,
) -> dict:
    started = time.monotonic()
    ollama_image = image_for_ollama(source, temp_dir, max_dimension)
    proposal, metrics = call_ollama(model, ollama_image, guidance)
    raw_summary = proposal["summary"]
    summary, warnings = clean_summary(proposal["summary"])
    normalization_notes: list[str] = []
    normalization_metrics: dict | None = None
    if any("초과 제안" in warning for warning in warnings):
        try:
            shortened, normalization_metrics = shorten_summary_with_ollama(
                model, proposal["summary"], proposal["rationale"]
            )
            normalized_summary, normalized_warnings = clean_summary(shortened)
            if not normalized_warnings:
                if summary_specificity_score(raw_summary, normalized_summary) >= summary_specificity_score(
                    raw_summary, summary
                ):
                    summary = normalized_summary
                    normalization_notes.append("초과 제목을 AI로 의미 축약함")
                else:
                    normalization_notes.append("초과 제목을 일반어 제거로 의미 축약함")
                # Drop only what the shortening actually fixed, and re-check the
                # name that is really being kept. Clearing the whole list here
                # also cleared "제안명에 개인정보 또는 비밀 값으로 보이는
                # 문자열이 있음" — so a name that was too long *and* looked like
                # it carried a secret came out unflagged and auto-approved.
                warnings = [w for w in warnings if "초과 제안" not in w]
                if SENSITIVE_VALUE.search(summary):
                    if not any("개인정보" in w for w in warnings):
                        warnings.append(
                            "제안명에 개인정보 또는 비밀 값으로 보이는 문자열이 있음"
                        )
                else:
                    warnings = [w for w in warnings if "개인정보" not in w]
        except Exception as error:
            normalization_notes.append(
                f"AI 의미 축약 실패로 단어 단위 축약 사용: {type(error).__name__}"
            )
    confidence = float(proposal["confidence"])
    if is_too_generic(summary):
        warnings.append("제안명이 화면의 고유한 내용을 충분히 나타내지 못함")
    review_required = bool(proposal["review_required"]) or confidence < 0.75 or bool(warnings)
    timestamp = timestamp_from_name(source)
    suggested_name = f"{timestamp}_{summary}{source.suffix.lower()}"
    return {
        "source": str(source),
        "suggested_name": suggested_name,
        "raw_summary": raw_summary,
        "summary": summary,
        "category": proposal["category"],
        "confidence": confidence,
        "review_required": review_required,
        "privacy_categories": proposal["privacy_categories"],
        "rationale": proposal["rationale"],
        "warnings": warnings,
        "normalization_notes": normalization_notes,
        "normalization_metrics": normalization_metrics,
        "metrics": metrics,
        "analysis_max_dimension": max_dimension,
        "wall_seconds": round(time.monotonic() - started, 3),
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("images", nargs="+", type=Path)
    parser.add_argument("--model", default="qwen3.5:9b")
    parser.add_argument("--max-dimension", type=int)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()

    results = []
    with tempfile.TemporaryDirectory(prefix="screenshot-renamer-") as temp_name:
        temp_dir = Path(temp_name)
        for index, source in enumerate(args.images, start=1):
            print(f"[{index}/{len(args.images)}] 분석 시작: {source.name}", flush=True)
            try:
                result = process(args.model, source, temp_dir, args.max_dimension)
            except Exception as error:
                result = {
                    "source": str(source),
                    "error": f"{type(error).__name__}: {error}",
                    "review_required": True,
                }
            results.append(result)
            if "suggested_name" in result:
                print(
                    f"  -> {result['suggested_name']} "
                    f"(신뢰도 {result['confidence']:.2f}, {result['wall_seconds']:.1f}초)",
                    flush=True,
                )
            else:
                print(f"  -> 오류: {result['error']}", flush=True)

    document = {
        "model": args.model,
        "source_files_modified": False,
        "results": results,
    }
    rendered = json.dumps(document, ensure_ascii=False, indent=2)
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(rendered + "\n", encoding="utf-8")
        print(f"결과 저장: {args.output}", flush=True)
    else:
        print(rendered)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
