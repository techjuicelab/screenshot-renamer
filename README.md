<p align="center">
  <img src="icon.png" width="180" alt="Screenshot Renamer icon">
</p>

<h1 align="center">Screenshot Renamer</h1>

<p align="center">
  Your screenshots, renamed to <b>what is actually in them</b> — by a vision model that never leaves your Mac.<br>
  <i>No upload · no API key · no subscription</i>
</p>

<p align="center"><a href="README.ko.md">한국어</a></p>

---

```
Screenshot 2026-03-27 at 7.51.03 PM.png
  →  20260327-195103_Google_Auth_Platform_OAuth_client_ID_생성.png
```

![Run pane](docs/screenshot-run-en.png)

A folder of `Screenshot 2026-…` files is a folder you cannot search. This app
reads each one with a local [Ollama](https://ollama.com) vision model, proposes
a name built from what is on screen, and lets you check every proposal against
the picture before a single file is touched.

## What it does

| | |
|---|---|
| **Analyze** | Finds auto-named screenshots in a folder, reads them with the vision model, proposes names |
| **Review** | Click a thumbnail to see the screenshot full size. Click a name to edit it. Exclude individual files. Defaults to showing only what the model was unsure about |
| **Pre-flight** | Changes nothing. Checks that sources exist, names are safe, nothing exceeds the 255-byte limit, and no two names collide by case or Unicode form |
| **Apply** | Writes a rollback record first, then renames |
| **Roll back** | Restores the original names from the latest record |

Names you edit and files you exclude are appended to the manifest as override
rows, so re-analyzing never overwrites them and an excluded file stays out of
the rename.

- **Resumable.** Stopping is safe; the next run continues, and finished files are never re-analyzed.
- **Privacy-aware naming.** The prompt forbids putting real personal values in a filename — a card-number screenshot becomes `카드번호`, never the digits.
- **Two passes.** The first read uses a downscaled copy. Anything with low confidence, an over-long name, or a sentence that trails off is re-read at full resolution.

## Install

Requires **macOS 14+**, Apple silicon, and [Ollama](https://ollama.com) running.

```bash
git clone https://github.com/techjuicelab/screenshot-renamer.git
cd screenshot-renamer
./build.sh
open -a ScreenshotRenamer
```

One `swiftc` invocation — no package manager, no Xcode project. The only thing
`build.sh` fetches is the [Sparkle](https://sparkle-project.org) 2.9.5
auto-updater, checked against a pinned SHA-256; if it cannot be downloaded the
build still succeeds, just without update checking. The app is installed to
`/Applications` (`~/Applications` if that is not writable; override with
`SR_INSTALL_DIR`) and signed ad-hoc unless a local signing certificate exists
(see below).

On first launch it watches wherever macOS saves screenshots
(`com.apple.screencapture location`, the Desktop unless you changed it). Pick a
different folder any time from the bottom left.

### Stop macOS asking for folder access after every build

An ad-hoc signature has no identity, so the app's designated requirement is the
code hash itself (`designated => cdhash H"…"`). Rebuild and the hash changes,
the requirement no longer matches, and macOS decides it has never seen this app.

```bash
./tools/make-signing-cert.sh   # once; asks for your login password
```

Signing with a certificate moves the requirement off the hash
(`certificate leaf = H"…"`), which does not change when the code does, so the
grant survives every rebuild. This is a *local* identity — not an Apple
Developer ID, and it will not satisfy Gatekeeper on anyone else's Mac. Without
it `build.sh` falls back to ad-hoc exactly as before.

### Settings (⌘,)

- **Watched folder** — also where settings and analysis history are kept
- **Analysis resolution** — shown with the **measured seconds per screenshot** from this folder's own manifest, and the projected time for what is waiting
- **Language** — English / 한국어 / match system

Resolution is the setting that decides the wait. Measured over 1,624
screenshots, time tracks the *image* token count at **r = 0.908** while the
generated text — always about 95 tokens — tracks it at **r = 0.047**. The model
spends its time reading, not writing, so halving the long edge quarters the
pixels and the wait falls with them.

## Choosing a model

Download and delete models inside the app. Any tag works, including ones
released after this build, so a new model needs no app update.

![Models pane](docs/screenshot-models-en.png)

Resident size is computed against this Mac's real memory to flag `Tight fit` and
`Too large`. The estimate is calibrated against a real reading rather than a
guess: `ollama ps` reports 18 GB resident for a 17 GB download at a 32K context,
so the overhead is about 6%, not the 25% an earlier version assumed.

Korean support is labelled by provenance, and **vendor documentation was not
accepted as evidence** — the Ollama qwen3.5 card says only "201 languages" and
never names Korean.

| Label | Meaning |
|---|---|
| `Korean verified` | Actually run against real Korean screenshots |
| `Korean benchmarked` | Measured by KMMMU (arXiv 2604.13058) |
| `Korean untested` | Not checked |
| `Weak Korean` | Korean absent from the supported languages, or English-oriented |

## Multiple Macs

Settings and analysis history live in `.screenshot-renamer/` **inside the
watched folder**. Put that folder in iCloud Drive and a second Mac only needs to
build the app to carry on.

- `app-config.json` keeps the model choice **per host**, so a 16 GB laptop and a 32 GB desktop are not forced onto the same model
- Manifests are **per model**, so switching models never mixes two models' proposals
- An existing manifest for the same model is adopted under whatever name it already has — a changed naming convention never re-analyzes finished work

**Concurrency caveat.** The Python side takes a real `flock`, but flock is local
to one kernel and cannot stop a second Mac. The app writes a
`<manifest>.claim.json` heartbeat into the shared folder and warns when another
host is mid-run. **This is not a distributed lock** — iCloud propagation is not
instant, so two Macs starting within seconds of each other can both proceed. It
closes the realistic accident: a run left going on the other machine.

## How it works

```
Sources/          SwiftUI app — model picker, progress, review, apply
pipeline/         Python analysis pipeline (standard library only)
tools/            icon generation, local signing certificate
```

The app drives the Python in `pipeline/` rather than reimplementing the analysis
in Swift. A copy ships inside the app bundle, so it works against a folder that
has never been touched.

**Scripts in the watched folder's `.screenshot-renamer/` win over the bundled
copy.** That is the hook for editing the prompt or the naming rules yourself, no
rebuild required.

`OLLAMA_HOST` is honoured by both the app and the pipeline, so a different port
or another machine's daemon works.

## Language

The interface speaks English and Korean and follows the system language by
default; pick one in Settings (⌘,).

**Generated filenames are Korean.** That is baked into the analysis prompt — edit
`pipeline/sample_qwen.py` to change it.

## Gotchas

- A `latest` tag guarantees nothing about size. Pin the tag if memory is tight
- The pipeline uses `/usr/bin/python3` (the system Python) and `sips`; no third-party packages
- The app is neither sandboxed nor notarized. It is meant to be built by the person running it
- Updates: with Sparkle embedded, the app checks this repository's `appcast.xml` (on raw.githubusercontent.com) once a day and from **Check for Updates…** in the app menu; an update is downloaded from GitHub Releases and installed only if its EdDSA signature verifies. Screenshots and filenames are never sent anywhere but your Ollama daemon

## License

MIT — see `LICENSE`.

The app icon ships with the repository. Replace `icon.png` and re-run
`./build.sh` to change it; `tools/make-icon.swift` fits arbitrary artwork to the
macOS icon grid.
