#!/bin/bash
# Run from the repository root. No hardware, real preferences or Live required.
set -eu
. macos/audio_settings.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
AUDIO_CONF="$tmp/audio.conf"
LIVE_PREFS="$tmp/Ableton"
AUDIO_TOOL=probe
unset NORNS_JACK_RATE NORNS_JACK_PERIOD
probe() {
    [ "$1" = --format ] || return 1
    case "$2" in
        "") printf '44100\t512\tStudio [A] & B\n' ;;
        "USB out") printf '96000\t128\tInterface\n' ;;
        "odd") printf '48000\t23\tInterface\n' ;;
        "unknown") printf '192000\t32\tInterface\n' ;;
        *) return 1 ;;
    esac
}
check() {
    read_audio_conf
    local actual="$AUDIO_SOURCE $JACK_RATE $JACK_PERIOD"
    if [ "$actual" != "$1" ]; then echo "expected $1, got $actual"; exit 1; fi
}
block() {
    cat <<EOT
time: info: Audio In Out: Begin of UpdateAudioStateStatic
time: info: Audio In Out: Driver Type: CoreAudio
time: info: Audio In Out: Output Device: $1 (0 In, 2 Out)
time: info: Audio In Out: Sample Rate: $2
time: info: Audio In Out: Output Buffer Size: $3 Samples
time: info: Audio In Out: End of UpdateAudioStateStatic
EOT
}
check "device 44100 512"
log="$LIVE_PREFS/Live 12.0/Log.txt"
mkdir -p "$(dirname "$log")"
block 'Studio [A] & B' 44100 128 > "$log"
check "Live 44100 128"
cat >> "$log" <<'STOP'
time: info: Audio In Out: Stop started
time: info: Audio In Out: Begin of UpdateAudioStateStatic
time: info: Audio In Out: Driver Type: CoreAudio
time: info: Audio In Out: End of UpdateAudioStateStatic
time: info: Audio In Out: Stop finished
STOP
check "Live 44100 128"
block 'Studio [A] & B' 48000 128 >> "$log"
check "device 44100 512"
block 'Other' 44100 128 >> "$log"
check "device 44100 512"
block 'Studio [A] & B' 44100 32 >> "$log"
check "device 44100 512"
block 'Studio [A] & B' 44100 64 >> "$log"
echo 'time: info: Audio In Out: Begin of UpdateAudioStateStatic' >> "$log"
check "device 44100 512"
printf 'output=USB out\nrate=88200\nperiod=1024\n' > "$AUDIO_CONF"
check "manual 88200 1024"
echo auto=1 >> "$AUDIO_CONF"
check "device 96000 128"
block Interface 96000 256 >> "$log"
check "Live 96000 256"
NORNS_JACK_PERIOD=64 check "override 96000 64"
NORNS_JACK_RATE=48000 NORNS_JACK_PERIOD=128 check "override 48000 128"
printf 'auto=1\noutput=odd\nperiod=128\n' > "$AUDIO_CONF"
check "device 48000 128"
printf 'auto=1\noutput=unknown\n' > "$AUDIO_CONF"
check "fallback 48000 256"
printf 'auto=1\noutput=gone\nrate=88200\nperiod=512\n' > "$AUDIO_CONF"
check "fallback 88200 512"
echo 'Audio settings tests passed'
