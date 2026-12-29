# Aius

<img src="icon/icon.png" width="128" alt="">

Aius Locutius was the Roman god who was only a voice.

Hold ⌃⌥, speak, release: the cleaned text is pasted in the front app. A short tap listens hands-free until the next tap or 30 s of silence, and Escape cancels. The settings change the shortcut, the hold, and whether one tap, two taps or none start the hands-free mode. Speech is transcribed on the Mac, and only the text goes to Cerebras, or to Groq when Cerebras is slow or fails. When both fail, the raw text is pasted.

![The two waves](docs/vague.gif)

![The settings and the dictionary](docs/reglages.png)

- `main.blood`: the dictation's states and events. `press.blood`: what a press of the shortcut does. `cut.blood`: pauses. `race.blood`: provider timing. `clean.blood`: prompt and answer checks. `names.blood`: the user's names. `fit.blood`: local caret-seam stitching.
- `native/mac.m`: microphone, speech engine, HTTPS, paste. `native/caret.m`: asynchronous caret-context probe. `native/shortcut.m`: the shortcut. `native/overlay.m`: the pill, in two styles. `native/scope.c`: the wave's motion, ported from [Hex](https://github.com/anomalyco/hex) (MIT, `vendor/LICENSE-hex`). `native/settings.m`: the settings window, drawn with `native/controls.m`.
- `./make.sh` builds and signs `build/Aius.app`. It needs [Blood](https://github.com/anomalyco/blood), the static libraries of [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp) 0.6.0 in `vendor/lib` (CMake, `TRANSCRIBE_METAL=ON`, `GGML_METAL_EMBED_LIBRARY=ON`) and a certificate in `.signing`.
- `tests/states.sh` plays presses of the shortcut to the dictation's states, and `tests/window.sh` clicks through the settings.
- `build/Aius.app/Contents/MacOS/aius file.wav` replays a recording at speaking speed and prints the result with its timings.

In `~/Library/Application Support/Aius`: `model.gguf`, `mots.txt` (the dictionary, `Anouk = Anouka, Anouque`: longer forms are replaced, forms of one or two letters are left to the language model) and `history.jsonl` (raw and cleaned texts). Timings are in `~/Library/Logs/Aius/aius.log`. API keys are in the Keychain, service `dictation-relay`, and are entered in the settings.
