<img src="icon/icon.png" width="128" alt="Aius icon">

# Aius

Fast, native voice dictation for macOS, written in [Blood](https://github.com/anomalyco/blood) and native Objective-C/C.

*Aius Locutius* was the Roman god who was only a voice.

Hold ⌃⌥, speak, release: your words are pasted right at the caret in the app you are using. A short tap listens hands-free until the next tap or 30 s of silence, and Escape cancels. Speech recognition runs on your Mac's GPU (Apple Silicon, Metal), so audio never leaves your machine. If you add a Cerebras or Groq API key, Aius can also send the transcript (plus up to 10 matching dictionary entries) to remove filler words and self-corrections. You can turn cleanup off at any time, and it is skipped in password fields.

![The two wave styles: Silk and Dots](docs/vague.gif)

![Settings and custom dictionary](docs/reglages.png)

## Quick start

You need an **Apple Silicon Mac** with **macOS 15 or later**, and about 600 MB of free space.

**1. Install the app and its speech model.** Paste this in Terminal. The model is a 528 MB download, so it can take a few minutes:

```sh
curl -fL https://github.com/AzaWoodyy/aius/releases/latest/download/Aius.zip -o /tmp/Aius.zip &&
ditto -xk /tmp/Aius.zip /Applications &&
mkdir -p -m 700 ~/Library/Application\ Support/Aius &&
curl -fL https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/resolve/main/cohere-transcribe-2.0-nano-Q8_0.gguf -o /tmp/aius-model.gguf &&
mv /tmp/aius-model.gguf ~/Library/Application\ Support/Aius/model.gguf &&
open /Applications/Aius.app
```

**2. Give the two permissions.** The Welcome window opens by itself. Click **Autoriser** next to each one:

- **Micro** (Microphone), to hear you.
- **Accessibilité** (Accessibility), for the shortcut and to paste the text. macOS opens System Settings: turn **Aius** on there.

When the three rows show **Autorisé**, **Autorisé** and **Prêt**, you are done.

**3. Dictate.** Click in any text field, hold <kbd>⌃</kbd><kbd>⌥</kbd>, speak, and release. The text appears at the caret. You can try it first in the box at the bottom of the Welcome window.

Aius has no Dock icon: it lives in the menu bar, where you find **Réglages** (settings).

**Optional: cleaner text.** Without a key, Aius pastes exactly what it heard, and nothing leaves your Mac. To remove the "um"s and self-corrections, open **Réglages → Nettoyage** and paste a [Cerebras](https://cloud.cerebras.ai/) or [Groq](https://console.groq.com/) API key. If the author gave you an **Accès Aius** key, paste it there instead.

### If something does not work

| What you see | What to do |
|---|---|
| macOS refuses to open the app | You downloaded it with a browser. Allow it in System Settings → Privacy & Security, or use the command above. The app is signed ad hoc and not notarized by Apple. |
| The model row does not say **Prêt** | The file must be named `model.gguf`, in `~/Library/Application Support/Aius/`. Aius loads it by itself once it is there. |
| Text is copied but not pasted | Turn Aius on in System Settings → Privacy & Security → Accessibility. After an update, run the two `tccutil` commands below first. |

### Update

Quit Aius from the menu bar, then run this. The model and your settings stay in place:

```sh
curl -fL https://github.com/AzaWoodyy/aius/releases/latest/download/Aius.zip -o /tmp/Aius.zip &&
ditto -xk /tmp/Aius.zip /Applications &&
open /Applications/Aius.app
```

If macOS stops pasting, reset the permission and give it again:

```sh
tccutil reset Accessibility local.aius
tccutil reset PostEvent local.aius
```

## Why Aius

- **Instant and quiet at rest:** `74.8 MB` memory footprint after launch (`−25%` vs `99.5 MB` earlier build; ~160 MB after prolonged dictation sessions), `0.0%` idle CPU with `0 Hz` wakeups, and a pre-prepared Direct HAL audio path that brings cold microphone start down from a `98 ms` median (`n=57`) to **`45 ms` median (`42–53 ms`)** while keeping macOS's orange mic indicator off at rest.
- **On-device speech recognition:** runs [Cohere Transcribe 2.0 Nano](https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf) (`Q8_0`) on Metal via [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp) — `11 ms` on short words, `92 ms` on 2 s clips, and `149–208 ms` on 8 s clips across 16, 24, 44.1, and 48 kHz inputs.
- **Optional guarded cleanup, not blind rewriting:** when enabled with an API key, cleanup prewarms HTTP/3 connections while you speak (`221–334 ms` live on Cerebras) and hedges adaptively by EWMA latency with a 30 s circuit breaker. Strict local checks reject hijacked answers, dropped clauses, lost negations, lost code/path/URL tokens, and prompt-tag leaks before anything is pasted.
- **Caret-aware pasting:** probes the surrounding text asynchronously so spacing, capitalization, and trailing periods fit seamlessly into prose, code editors, terminals, and search fields, while restoring your clipboard afterwards.
- **Personal phonetic dictionary:** map proper nouns and technical terms (`Anouk = Anouka, Anouque`) locally and send only up to 10 phonetically matching candidates when cleanup runs.
- **Flexible shortcuts & hands-free:** customize the shortcut (modifiers, `fn`, function keys, or chords), hold-to-talk, single-tap or double-tap hands-free, and two minimal pill waves (*Silk* and *Dots*, rendered on ping-pong `IOSurface` buffers).

> **Note:** the app interface is currently in French. Cleanup supports bilingual French/English technical dictation.

## Performance

Measured on an Apple M4 (16 GB, macOS 27.2) with `cohere-transcribe-2.0-nano-Q8_0.gguf` on Metal.

![Measured performance](docs/benchmark.png)

| Metric | Measured on M4 |
|---|---|
| Memory after launch (`phys_footprint`) | **74.8 MB** (vs 99.5 MB before, −25%; ~160 MB after prolonged sessions) |
| Idle CPU / wakeups | **0.0% CPU**, **0 Hz** wakeups (vs 164 Hz before; `NSDate.distantFuture` + `GGML_METAL_NO_RESIDENCY=1`) |
| Cold microphone ready | **45 ms** median (`42–53 ms`, `n=5`) vs **98 ms** median (`n=57`) before; orange dot off at rest |
| Benchmark STT — 0.5 s / 0.9 s (`16 kHz`) | **11 ms** / **16 ms** (1 s trailing zero-pad stops short-clip hallucinations) |
| Benchmark STT — 2.0 s (`16 kHz`) | **92 ms** |
| Benchmark STT — 8.0 s (`48` / `44.1` / `24 kHz`) | **149 ms** / **173 ms** / **208 ms** (Kaiser `vDSP_desamp` + streaming `AudioConverter`) |
| Optional cloud cleanup (Cerebras) | **284–376 ms** offline replay (**221–334 ms** live with HTTP/3 prewarm) |
| Live release → pasted (42–50 s dictations) | **313–342 ms** (2–37 ms final STT via pause drafts + live Cerebras cleanup) |

## Privacy & security

Aius has **zero telemetry** and never sends audio off your Mac.

- **Local speech:** microphone capture, resampling, VAD, and transcription all stay on-device. Audio chunks are `mmap`-allocated on demand and returned to macOS via `madvise(MADV_FREE_REUSABLE)` 3 s after dictation ends.
- **Optional cloud cleanup:** when cleanup is turned on in **Nettoyage**, Aius sends only the transcribed text and up to 10 matching dictionary entries over HTTPS/HTTP3 to `api.cerebras.ai` (and `api.groq.com` if configured as backup). With an invited Aius key, the same text goes through `aius.enzoneault.dev`, which forwards it to Cerebras and never stores or logs it. To answer sooner, Aius sends the text at each pause in your speech, before you stop: a dictation you then cancel with Escape may already have been sent. While you record, it also sends empty `HEAD /models` warm-up requests to keep TLS/HTTP3 connections hot (for the Aius relay, a `GET /models` with the key, over HTTP/2). Turn cleanup off in the menu bar or settings for 100% offline interactive dictation (note: the CLI WAV replay mode uses any saved Keychain provider key regardless of the menu toggle).
- **Password fields excluded:** when macOS Secure Input is active or the focused control is a password field, Aius skips both cloud cleanup and local history.
- **Local history & logs:** dictations are stored in plaintext in `~/Library/Application Support/Aius/history.jsonl` (`0600` inside a `0700` folder) until you clear or delete them in **Historique**. Timing logs go to `~/Library/Logs/Aius/aius.log` (`0600`) and never contain dictated text.
- **API keys:** keys are stored in the macOS login Keychain under service `dictation-relay` via `/usr/bin/security`. This avoids password prompts after local rebuilds; the trade-off is that another process running under your user account can also query `/usr/bin/security` for that item without prompting.

## Build it yourself

Needs Xcode Command Line Tools, `cmake`, and [Blood](https://github.com/anomalyco/blood) **0.0.26**.

1. **Install Blood 0.0.26:**

```sh
curl -fsSL https://github.com/anomalyco/blood/raw/HEAD/tools/install/install.sh | sh -s -- --version 0.0.26
export PATH="$HOME/.blood/bin:$PATH"
```

2. **Build the vendored `transcribe.cpp` v0.6.0 static libraries** into `vendor/lib/`:

```sh
./scripts/build-vendor.sh
```

3. **Download the speech model** (`Q8_0`, ~528 MB) from [handy-computer/cohere-transcribe-2.0-nano-gguf](https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf) and save it as:

```sh
~/Library/Application Support/Aius/model.gguf
```

4. **Build `build/Aius.app`:**

```sh
./make.sh
rm -rf /Applications/Aius.app && ditto build/Aius.app /Applications/Aius.app
open /Applications/Aius.app
```

### Permissions & local signing

Aius asks for **Microphone** (to listen) and **Accessibility** (to observe the global shortcut, probe caret context, and paste with ⌘V). Without Accessibility, Aius still transcribes and copies the result to the clipboard.

By default `./make.sh` signs ad hoc (`codesign --sign -`). Because macOS ties Accessibility permissions to a binary's code signature, an ad-hoc build may require re-granting permission after rebuilds. To keep permissions stable across rebuilds, place a local self-signed code-signing keychain in `.signing/t.keychain-db` and certificate in `.signing/c.pem` (gitignored); `./make.sh` picks it up automatically.

## Develop & test

```sh
blood check                # typecheck Blood sources
blood test                 # 31 unit tests (clean, cut, fit, names, press, race)
./tests/states.sh          # 52 state-machine & shortcut scenarios (no vendor/lib needed)
./tests/window.sh          # AppKit UI, overlay, caret & shortcut tests (ASan + UBSan)
```

Replay any recording at speaking speed through the pipeline and print JSON timings (uses cloud cleanup whenever a provider key is saved in Keychain):

```sh
build/Aius.app/Contents/MacOS/aius path/to/recording.wav
```

## Architecture

| File | Role |
|---|---|
| `main.blood` | Dictation state machine, event loop, provider orchestration |
| `press.blood` | Hold, single-tap, double-tap, and hands-free press rules |
| `cut.blood` | Incremental O(1) pause and long-phrase boundary detector (`CutState`) |
| `race.blood` | Adaptive EWMA hedging, transport circuit breaker, half-open recovery |
| `clean.blood` | Cleanup prompt, tag isolation, and anti-hallucination guardrails |
| `names.blood` | Custom phonetic dictionary matching and single-pass replacement |
| `fit.blood` | Caret-seam spacing, capitalization, and terminal/code normalization |
| `native/mac.m` | Direct HAL capture, SPSC ring, 16 kHz vDSP/AudioConverter resampler, adaptive VAD, chunked `madvise` store, `transcribe.cpp` Metal worker, HTTP/3 client, clipboard & paste |
| `native/caret.m` | Asynchronous Accessibility caret-context probe and secure-field detection |
| `native/shortcut.m` | Global hotkey monitor with permission/sleep recovery |
| `native/overlay.m`, `native/scope.c` | 60 Hz ping-pong `IOSurface` pill (*Silk* & *Dots* waves) |
| `native/settings.m`, `native/controls.m` | Menu bar settings, dictionary, history, cleanup, and Welcome windows |
| `scripts/build-vendor.sh`, `make.sh` | Reproducible `transcribe.cpp` v0.6.0 static build and `.app` bundler |

## License

[MIT](LICENSE).

Third-party notices:
- Wave motion (`native/scope.c`) ported from [Hex](https://github.com/anomalyco/hex) (MIT, [vendor/LICENSE-hex](vendor/LICENSE-hex)).
- Local inference uses [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp) (MIT, [vendor/LICENSE-transcribe.cpp](vendor/LICENSE-transcribe.cpp)) and [ggml](https://github.com/ggml-org/ggml) (MIT, [vendor/LICENSE-ggml](vendor/LICENSE-ggml)).
- Default speech model: [Cohere Transcribe 2.0 Nano](https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf) (Apache-2.0, downloaded separately by the user).
