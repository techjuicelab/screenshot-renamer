# Screenshot Renamer · 스크린샷 이름 정리

macOS 자동 저장명 스크린샷을 **로컬 비전 모델**로 읽어 내용을 담은 파일명으로 바꾸는 앱입니다.
이미지는 이 맥을 떠나지 않습니다 — 분석은 전부 [Ollama](https://ollama.com)로 로컬에서 돌아갑니다.

*A macOS app that reads your auto-named screenshots with a **local** vision model and renames them
to something you can search for. Nothing leaves the machine — all analysis runs through Ollama.*

![실행 화면](docs/screenshot-run-ko.png)

```
Screenshot 2026-03-27 at 7.51.03 PM.png
  →  20260327-195103_Google_Auth_Platform_OAuth_client_ID_생성.png
```

---

## 무엇을 하나 · What it does

| | |
|---|---|
| **분석** | 폴더에서 자동 저장명 스크린샷을 찾아 비전 모델로 읽고 이름을 제안합니다 |
| **검토** | 썸네일을 클릭하면 크게 봅니다. 이름을 클릭해 고치고, 개별 항목을 제외할 수 있습니다. 모델이 확신하지 못한 항목만 걸러 보는 게 기본값입니다 |
| **사전 검사** | 파일을 하나도 바꾸지 않고 원본 존재·이름 안전성·255바이트 한도·목적지 충돌·대소문자/Unicode 충돌을 전부 확인합니다 |
| **적용** | 되돌리기 기록을 먼저 저장한 뒤 실제 파일명을 바꿉니다 |
| **되돌리기** | 가장 최근 기록으로 원래 이름을 복원합니다 |

검토 화면에서 고친 이름과 제외 표시는 매니페스트에 override 행으로 덧붙습니다.
다시 분석해도 덮어쓰이지 않고, 제외한 파일은 이름 변경에서 빠집니다.

- 중단해도 다음 실행에서 이어집니다. 이미 처리한 파일은 다시 분석하지 않습니다.
- 이름에 개인정보 **값**은 넣지 않고 종류만 표현합니다 (`카드번호` O, 실제 번호 X).
- 첫 분석은 축소본으로 하고, 확신이 낮거나 길이가 넘치거나 문장이 끊긴 항목만 원본 해상도로 다시 읽습니다.

## 설치 · Install

요구 사항: **macOS 14+**, Apple Silicon, [Ollama](https://ollama.com) 실행 중.

```bash
git clone https://github.com/techjuicelab/screenshot-renamer.git
cd screenshot-renamer
./build.sh
open ~/Applications/ScreenshotRenamer.app
```

의존성 없음. `swiftc` 한 번과 ad-hoc 서명으로 끝납니다. 별도 패키지 매니저도, Xcode 프로젝트도 없습니다.

처음 실행하면 macOS 스크린샷 저장 위치(`com.apple.screencapture location`, 기본값은 데스크탑)를
감시 폴더로 잡습니다. 왼쪽 아래에서 언제든 바꿀 수 있습니다.

### 매번 권한을 묻지 않게 하기

기본값인 ad-hoc 서명에는 신원이 없어서, 앱의 designated requirement가 코드 해시 그 자체가 됩니다
(`designated => cdhash H"…"`). 빌드할 때마다 해시가 바뀌니 macOS는 **처음 보는 앱**으로 판단해
폴더 접근을 다시 묻습니다.

```bash
./tools/make-signing-cert.sh   # 한 번만. 로그인 암호를 한 번 물어봅니다
```

로컬 코드 서명 인증서를 만들면 요구사항이 해시에서 인증서로 옮겨가
(`certificate leaf = H"…"`) 재빌드해도 권한이 유지됩니다. Apple Developer ID가 아니라
다른 맥의 Gatekeeper는 통과하지 못하며, 한 대의 맥이 자기 도구를 재빌드할 때
권한을 다시 부여하지 않기 위한 것입니다. 인증서가 없으면 `build.sh`는 그대로 ad-hoc으로 동작합니다.

### 설정 (⌘,)

- **감시 폴더** — 설정과 분석 기록이 저장되는 위치
- **분석 해상도** — 매니페스트에서 계산한 **실측 초/장**과 대기분 예상 소요 시간을 함께 표시합니다.
  시간은 이미지 토큰 수에 거의 비례하므로(실측 r=0.908) 긴 변을 줄이면 그만큼 빨라집니다
- **언어** — 한국어 / English / 시스템 설정

## 모델 고르기 · Choosing a model

앱 안에서 바로 내려받고 지울 수 있습니다. 카탈로그에 없는 태그도 직접 입력하면 되므로,
이 빌드 이후에 나온 모델도 앱 업데이트 없이 쓸 수 있습니다.

![모델 화면](docs/screenshot-models-en.png)

이 맥의 실제 메모리로 상주 크기를 계산해 `여유 없음` / `메모리 부족`을 표시합니다.
상주 추정치는 `ollama ps` 실측(17GB 다운로드 → 18GB 상주, 32K 컨텍스트)에 맞춰 보정했습니다.

한국어 표시는 출처를 구분합니다. **벤더 문서는 근거로 쓰지 않았습니다** —
Ollama의 qwen3.5 카드는 "201 languages"라고만 하고 한국어를 명시하지 않습니다.

| 표시 | 뜻 |
|---|---|
| `한국어 실측함` | 실제 한국어 스크린샷으로 확인함 |
| `한국어 벤치마크 있음` | KMMMU (arXiv 2604.13058) 측정치가 있음 |
| `한국어 미검증` | 확인한 바 없음 |
| `한국어 취약` | 공식 지원 언어에 한국어가 없거나 영어 위주 |

## 여러 맥에서 쓰기 · Multiple Macs

설정과 분석 기록은 **감시 폴더 안** `.screenshot-renamer/`에 저장됩니다.
폴더를 iCloud Drive에 두면 다른 맥에서 앱만 빌드해도 이어서 쓸 수 있습니다.

- `app-config.json` — 모델 설정은 **호스트별**로 저장됩니다. 16GB 맥북과 32GB 데스크탑이 서로 다른 모델을 씁니다
- 매니페스트는 **모델별로 분리**되어 모델을 바꿔도 기존 결과가 섞이지 않습니다
- 같은 모델의 기존 매니페스트는 파일명이 달라도 이어받습니다. 이름 규칙이 바뀌었다고
  완료된 분석을 전부 다시 돌리는 일은 없습니다

**동시 실행 주의.** Python 쪽 `flock`은 커널 로컬이라 다른 맥을 막지 못합니다.
앱은 공유 폴더에 `<manifest>.claim.json` 하트비트를 쓰고 다른 호스트의 실행을 감지해 경고합니다.
**분산 락이 아닙니다** — iCloud 전파가 즉시가 아니라서 몇 초 안에 양쪽이 시작하면 둘 다 통과합니다.
현실적인 사고(다른 맥에 켜둔 채 잊은 실행)만 막습니다.

## 구조 · How it works

```
Sources/          SwiftUI 앱 — 모델 선택·진행·검토·적용 UI
pipeline/         Python 분석 파이프라인 (표준 라이브러리만 사용)
tools/            아이콘 생성 스크립트
```

앱은 분석을 Swift로 다시 구현하지 않고 `pipeline/`의 Python을 그대로 구동합니다.
파이프라인 사본은 앱 번들 안에 들어가므로 어떤 폴더에서도 바로 동작합니다.

**감시 폴더 안 `.screenshot-renamer/`에 스크립트가 있으면 그쪽이 우선합니다.**
프롬프트나 이름 규칙을 직접 고치고 싶을 때 쓰는 경로입니다 — 앱을 다시 빌드할 필요가 없습니다.

`OLLAMA_HOST` 환경변수를 존중하므로 다른 포트나 다른 머신의 데몬도 쓸 수 있습니다.

## 언어 · Language

앱 UI는 한국어와 영어를 지원하고 기본값은 시스템 언어를 따릅니다. 설정(⌘,)에서 직접 고를 수 있습니다.

**단, 파일명은 한국어로 생성됩니다.** 분석 프롬프트가 한국어 요약을 요구하도록 작성돼 있습니다.
다른 언어로 이름을 붙이려면 `pipeline/sample_qwen.py`의 프롬프트를 고쳐야 합니다.

*The UI speaks Korean and English, but the generated **filenames are Korean** — that is baked into the
analysis prompt. Edit `pipeline/sample_qwen.py` to change it.*

## 알려진 함정 · Gotchas

- `qwen3.6:latest` 같은 `latest` 태그는 크기를 보장하지 않습니다. 메모리가 빠듯하면 태그를 고정하세요
- 파이프라인은 `/usr/bin/python3`(시스템 파이썬)과 `sips`를 씁니다. 서드파티 패키지는 필요 없습니다
- 앱은 샌드박스가 아니고 공증되지 않았습니다. 직접 빌드해서 쓰는 것을 전제로 합니다

## 라이선스

MIT. `LICENSE` 참고.

앱 아이콘은 이 저장소와 함께 배포됩니다. `icon.png`를 바꾼 뒤 `./build.sh`를 다시 돌리면 반영됩니다.
원본 아트워크에서 macOS 아이콘 규격으로 맞추는 스크립트는 `tools/make-icon.swift`에 있습니다.
