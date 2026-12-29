# Aius

<img src="icon/source.png" width="160" alt="">

Aius Locutius was the Roman god who was only a voice.

Hold ⌃⌥, speak, release: the cleaned text is pasted in the front app. A short tap listens hands-free until the next tap, and Escape cancels. Speech is transcribed on the Mac, and only the text goes to Groq, or to Cerebras when Groq is slow or fails. When both fail, the raw text is pasted.

![The two waves](docs/vague.gif)

- `main.blood`: the dictation's states and events. `cut.blood`: pauses. `race.blood`: provider timing. `clean.blood`: prompt and answer checks. `names.blood`: the user's names.
- `native/mac.m`: microphone, hotkey, speech engine, HTTPS, paste. `native/overlay.m`: the pill, in two styles (menu "Vague"). `native/scope.c`: the wave's motion, ported from [Hex](https://github.com/anomalyco/hex) (MIT, `vendor/LICENSE-hex`). `native/dictionary.m`: the dictionary window.
- `./make.sh` builds and signs `build/Aius.app`. It needs [Blood](https://github.com/anomalyco/blood), the static libraries of [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp) 0.6.0 in `vendor/lib` (CMake, `TRANSCRIBE_METAL=ON`, `GGML_METAL_EMBED_LIBRARY=ON`) and a certificate in `.signing`.
- `build/Aius.app/Contents/MacOS/aius file.wav` replays a recording at speaking speed and prints the result with its timings.

In `~/Library/Application Support/Aius`: `model.gguf`, `mots.txt` (the dictionary, `Handy = Andy, Andi`: longer forms are replaced, forms of one or two letters are left to the language model) and `history.jsonl` (raw and cleaned texts). Timings are in `~/Library/Logs/Aius/aius.log`. API keys are in the Keychain, service `dictation-relay`.
