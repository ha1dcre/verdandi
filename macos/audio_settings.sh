# Sourced by norns.sh (bash 3.2). Keep saved manual choices separate from this launch.
valid_rate() { case "$1" in 44100|48000|88200|96000) return 0 ;; *) return 1 ;; esac; }
valid_period() { case "$1" in 64|128|256|512|1024) return 0 ;; *) return 1 ;; esac; }

# CoreAudio can report a per-client buffer (often 512 even with Live at 128).
# Use only the most recent Live log, and only a complete CoreAudio status block
# for this output and rate. Never source the file or copy its contents to logs.
live_period() {
    local file latest=""
    [ -n "$1" ] || return 0
    for file in "$LIVE_PREFS"/Live\ */Log.txt; do
        if [ -f "$file" ] && [ -r "$file" ] && [ "$file" -nt "$latest" ]; then latest="$file"; fi
    done
    [ -n "$latest" ] || return 0
    tail -c 1048576 "$latest" 2>/dev/null | LC_ALL=C OUTPUT_NAME="$1" awk -v rate="$2" '
        /: Audio In Out: / {
            sub(/^.*: Audio In Out: /, "")
            sub(/\r$/, "")
            # Live writes a final block without rate or buffer when quitting.
            if ($0 == "Stop started") stopping = 1
            if ($0 == "Stop finished" || $0 == "Constructor started") stopping = 0
            if (stopping) next
            if ($0 == "Begin of UpdateAudioStateStatic") {
                active = 1
                core = device = same_rate = 0
                period = result = ""
            }
            if (!active) next
            if ($0 == "Driver Type: CoreAudio") core = 1
            if (sub(/^Output Device: /, "")) {
                sub(/ \([0-9]+ In, [0-9]+ Out\)$/, "")
                device = ($0 == ENVIRON["OUTPUT_NAME"])
            }
            if ($0 == "Sample Rate: " rate) same_rate = 1
            if ($0 ~ /^Output Buffer Size: [0-9]+ Samples$/) period = $4
            if ($0 == "End of UpdateAudioStateStatic") {
                if (core && device && same_rate) result = period
                active = 0
            }
        }
        END {print result}
    '
}

read_audio_conf() {
    JACK_IN=""
    JACK_OUT=""
    SAVED_RATE=48000
    SAVED_PERIOD=256
    AUDIO_AUTO=1
    if [ -f "$AUDIO_CONF" ]; then
        local k v
        AUDIO_AUTO=0  # pre-Auto files represent an explicit choice
        while IFS='=' read -r k v; do
            case "$k" in
            input) JACK_IN="$v" ;;
            output) JACK_OUT="$v" ;;
            auto) [ "$v" = 1 ] && AUDIO_AUTO=1 ;;
            rate) valid_rate "$v" && SAVED_RATE="$v" ;;
            period) valid_period "$v" && SAVED_PERIOD="$v" ;;
            esac
        done < "$AUDIO_CONF"
    fi
    JACK_RATE="$SAVED_RATE"
    JACK_PERIOD="$SAVED_PERIOD"
    AUDIO_SOURCE=manual
    if [ "$AUDIO_AUTO" = 1 ]; then
        local format rate period name live
        AUDIO_SOURCE=fallback
        if format=$("$AUDIO_TOOL" --format "$JACK_OUT" 2>/dev/null); then
            IFS=$'\t' read -r rate period name <<< "$format"
            if valid_rate "$rate"; then
                JACK_RATE="$rate"
                AUDIO_SOURCE=device
                valid_period "$period" && JACK_PERIOD="$period"
                live=$(live_period "$name" "$rate")
                if valid_period "$live"; then
                    JACK_PERIOD="$live"
                    AUDIO_SOURCE=Live
                fi
            fi
        fi
    fi
    JACK_RATE="${NORNS_JACK_RATE:-$JACK_RATE}"
    JACK_PERIOD="${NORNS_JACK_PERIOD:-$JACK_PERIOD}"
    if [ -n "${NORNS_JACK_RATE:-}${NORNS_JACK_PERIOD:-}" ]; then AUDIO_SOURCE=override; fi
}
