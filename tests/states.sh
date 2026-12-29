#!/bin/sh
# Plays presses of the shortcut to the real states of main.blood, with a fake Mac and a simulated clock.
set -eu
cd "$(dirname "$0")/.."
PATH="$HOME/.blood/bin:$PATH"
dir=build/states
mkdir -p "$dir/native"
cp ./*.blood "$dir/"
cp tests/states/package.txt "$dir/package.blood"
cp tests/states/fake.c "$dir/native/"
cd "$dir"
blood build -o states
bad=0
# hold, taps, cleanup, "time:event:value ...", name, what must happen
t() {
    got=$(HOLD=$1 TAPS=$2 CLEAN=$3 SCRIPT="$4 20000:0:0" ./states | sed 's/ *$//')
    if [ "$got" = "$6" ]; then echo "ok   $5"; else printf 'FAIL %s\n  want %s\n  got  %s\n' "$5" "$6" "$got"; bad=1; fi
}
# When still speaking at release, adaptive post-roll adds 130 ms (140 ms at 20 ms ticks) to avoid clipping final consonants.
P="stt(1140 ms) ask paste(Brut dit.) stop done"
t 1 1 1 "0:1:0 1000:2:1000" "hold then release" "mic LISTEN CLEAN $P"
t 1 1 1 "0:1:0 100:2:100 1000:1:0 1100:2:100" "one tap" "mic LISTEN CLEAN $P"
t 1 0 1 "0:1:0 100:2:100" "tap dropped" "mic LISTEN stop hide"
t 1 2 1 "0:1:0 100:2:100" "lone tap" "mic LISTEN stop hide"
t 1 2 1 "0:1:0 100:2:100 300:1:0 400:2:100 1000:1:0 1100:2:100" "two taps, wave not restarted" "mic LISTEN CLEAN $P"
t 1 2 1 "0:1:0 100:2:100 300:1:0 900:2:600 1000:1:0" "second tap held" "mic LISTEN CLEAN $P"
t 1 2 1 "0:1:0 1000:2:1000" "two-tap mode still holds" "mic LISTEN CLEAN $P"
t 0 2 1 "0:1:0 100:2:100" "two taps only: lone tap" "mic stop hide"
t 0 2 1 "0:1:0 100:2:100 300:1:0 400:2:100 1000:1:0" "two taps only" "mic LISTEN CLEAN $P"
t 0 2 1 "0:1:0 1000:2:1000" "two taps only: long press" "mic stop hide"
t 0 1 1 "0:1:0 800:2:800 1000:1:0" "one tap only: long press" "mic LISTEN CLEAN $P"
t 1 1 1 "0:1:0 100:2:100 500:3:0" "escape hands-free" "mic LISTEN stop hide"
t 1 2 1 "0:1:0 100:2:100 200:3:0 300:1:0 1300:2:1000" "escape between taps" "mic LISTEN stop hide mic LISTEN CLEAN $P"
t 1 2 1 "0:1:0 100:2:100 600:1:0 1600:2:1000" "slow second press is a new dictation" "mic LISTEN stop hide mic LISTEN CLEAN $P"
t 1 1 0 "0:1:0 1000:2:1000" "cleanup off" "mic LISTEN CLEAN stt(1140 ms) paste(euh brut dit) stop done"
t 1 1 1 "0:1:0 1000:2:1000 1060:3:0" "escape during post-roll cancels" "mic LISTEN CLEAN stop hide"
export QUIET="940-1200"
t 1 1 1 "0:1:0 1000:2:1000" "quiet at release skips post-roll" "mic LISTEN CLEAN stt(1000 ms) ask paste(Brut dit.) stop done"
export QUIET="1000-1200"
t 1 1 1 "0:1:0 1000:2:1000" "silence after release exits post-roll early" "mic LISTEN CLEAN stt(1060 ms) ask paste(Brut dit.) stop done"
export QUIET="600-1000"
t 1 1 1 "0:1:0 1000:2:1000" "silence before the release: transcribed early" "mic LISTEN stt(780 ms) CLEAN ask paste(Brut dit.) stop done"
t 1 1 1 "0:1:0 840:2:840" "release while the early one runs: waits for it" "mic LISTEN stt(780 ms) CLEAN ask paste(Brut dit.) stop done"
t 1 1 1 "0:1:0 1500:2:1500" "speech after the silence: all of it again" "mic LISTEN stt(780 ms) CLEAN stt(1640 ms) ask paste(Brut dit.) stop done"
t 1 1 1 "0:1:0 100:2:100 840:3:0" "escape drops the early one" "mic LISTEN stt(780 ms) drop stop hide"
export SOFT="820-1000"
t 1 1 1 "0:1:0 1000:2:1000" "a breath after the silence starts one early one, not one per tick" "mic LISTEN stt(780 ms) drop CLEAN stt(1140 ms) ask paste(Brut dit.) stop done"
export QUIET="12500-13400" SOFT="12820-12840"
t 1 1 1 "0:1:0 14500:2:14500" "a draft that heard past the cut: nothing heard twice" "mic LISTEN stt(12680 ms) stt(13020 ms) CLEAN stt(1620 ms) ask paste(Brut dit.) stop done"
export SOFT=""
export QUIET="12500-13200 14000-14500"
t 1 1 1 "0:1:0 14500:2:14500" "a long phrase cut at its pause is not transcribed twice" "mic LISTEN stt(12680 ms) stt(1380 ms) CLEAN ask paste(Brut dit.) stop done"
exit $bad
