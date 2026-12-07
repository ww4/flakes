# vhs-capture — record one VHS tape from the Elgato Video Capture stick
# to a lossless file, with a live preview, stopping on its own at end of tape.
#
#   vhs-capture [tape-name]       (prompts for a name if none given)
#
# Output, per tape, in $VHS_DIR (default /srv/vhs-capture):
#   <name>.mkv           FFV1 video (4:2:2, intra-only) + FLAC audio, lossless
#   <name>.capture.log   ffmpeg's log
#   <name>.stats         1 fps signal stats (what the end-of-tape detector read)
#   <name>.json          summary: duration, dup/drop counts, why it stopped
#
# Stops when: you press q in this window, the picture has been a flat screen
# (VCR blue/black background) for VHS_BLANK_SECS, the stick stops delivering
# frames for VHS_STALL_SECS, or VHS_MAX_SECS is reached. The flat tail is left
# in the file and its start is written to the .json (content_end_s); trimming
# happens later in cleanup, never by deleting anything here.
#
# Knobs (environment): VHS_DIR VHS_INPUT=composite|svideo VHS_VIDEO_DEV
#   VHS_AUDIO_SOURCE (a PipeWire/Pulse source name) VHS_BLANK_SECS=120
#   VHS_STALL_SECS=60 VHS_MAX_SECS=22200 (6h10m, a T-120 in EP)
#   VHS_MIN_FREE_GB=40 VHS_NO_PREVIEW=1 VHS_TEST=1 (synthetic source, no hardware)

VHS_DIR=${VHS_DIR:-/srv/vhs-capture}
VHS_INPUT=${VHS_INPUT:-composite}   # the Samsung DVD-V2000 sends VHS out composite only (S-Video is DVD-only)
VHS_BLANK_SECS=${VHS_BLANK_SECS:-120}
VHS_STALL_SECS=${VHS_STALL_SECS:-60}
VHS_MAX_SECS=${VHS_MAX_SECS:-22200}
VHS_MIN_FREE_GB=${VHS_MIN_FREE_GB:-40}

die() { echo "vhs-capture: $*" >&2; timeout 5 notify-send -u critical "VHS capture" "$*" 2>/dev/null || true; exit 1; }

# --- name -------------------------------------------------------------------
name=${1:-}
if [ -z "$name" ]; then
  read -r -p "Tape name (e.g. christmas-1994): " name
fi
name=$(printf '%s' "$name" | tr '[:upper:] ' '[:lower:]-' | tr -cd 'a-z0-9._-')
[ -n "$name" ] || die "no tape name given"

mkdir -p "$VHS_DIR" || die "cannot create $VHS_DIR"
base="$VHS_DIR/$name"
n=2
while [ -e "$base.mkv" ]; do base="$VHS_DIR/$name-$n"; n=$((n + 1)); done
name=$(basename "$base")

free_gb=$(df --output=avail -BG "$VHS_DIR" | tail -1 | tr -dc '0-9')
[ "$free_gb" -ge "$VHS_MIN_FREE_GB" ] \
  || die "only ${free_gb} GB free in $VHS_DIR (need ${VHS_MIN_FREE_GB}; a tape is ~25 GB/hour). Copy old captures off first."

# --- sources ------------------------------------------------------------------
if [ -n "${VHS_TEST:-}" ]; then
  # Synthetic: 20 s of test pattern, then flat blue (what a VCR shows past the end).
  vin=(-re -f lavfi -i "testsrc2=size=720x480:rate=30000/1001,format=yuyv422,trim=duration=20[a];color=c=0x0000c0:size=720x480:rate=30000/1001,format=yuyv422[b];[a][b]concat=n=2:v=1:a=0")
  ain=(-re -f lavfi -i "sine=frequency=440:sample_rate=48000")
  vdesc="synthetic"; adesc="synthetic"
else
  dev=${VHS_VIDEO_DEV:-}
  if [ -z "$dev" ]; then
    for d in /sys/class/video4linux/video*; do
      [ -e "$d/device/driver" ] || continue
      # The stick on marcus is the Elgato Video Capture V2 (0fd9:0037, cx231xx);
      # the original Elgato stick is em28xx. Accept either.
      # (The glob is video* only, so the stick's vbi0 node is never picked.)
      case "$(basename "$(readlink -f "$d/device/driver")")" in
        cx231xx|em28xx) dev=/dev/$(basename "$d"); break ;;
      esac
    done
  fi
  [ -n "$dev" ] && [ -e "$dev" ] || die "capture stick not found — is the Elgato plugged in? (no cx231xx/em28xx video device)"

  # Pick the input by name; the drivers call them e.g. "Composite1" / "S-Video".
  want='s-video|svideo'; [ "$VHS_INPUT" = composite ] && want='composite'
  idx=$(v4l2-ctl -d "$dev" --list-inputs | awk -v want="$want" '
    /^[[:space:]]*Input[[:space:]]*:/ { i=$NF }
    /^[[:space:]]*Name[[:space:]]*:/  { n=tolower($0); if (n ~ want && i != "") { print i; exit } }')
  [ -n "$idx" ] || die "no $VHS_INPUT input on $dev — inputs are: $(v4l2-ctl -d "$dev" --list-inputs | grep -i name | tr -s ' ' | tr '\n' ';')"
  v4l2-ctl -d "$dev" -i "$idx" >/dev/null || die "could not select input $idx on $dev"
  v4l2-ctl -d "$dev" -s ntsc >/dev/null || die "could not set NTSC on $dev"

  # Audio: through PipeWire when there is a desktop session (chris at the
  # launcher), straight from ALSA when there is none (the agent over SSH, which
  # has no PipeWire of its own). VHS_AUDIO_SOURCE=alsa:<card> forces ALSA.
  asrc=${VHS_AUDIO_SOURCE:-}
  if [ -z "$asrc" ] && pactl info >/dev/null 2>&1; then
    asrc=$(pactl list short sources | awk '!/\.monitor/ && tolower($2) ~ /cx231xx|em28|elgato|usbtv|video_capture/ { print $2; exit }')
  fi
  if [ -z "$asrc" ]; then
    card=$(awk -F'[][]' '/^ *[0-9]+ \[/ { id=$2; gsub(/ /, "", id); if (tolower($0) ~ /cx231xx|em28xx|usbtv/) { print id; exit } }' /proc/asound/cards)
    [ -n "$card" ] && asrc="alsa:$card"
  fi
  [ -n "$asrc" ] || die "no audio device from the stick — /proc/asound/cards shows: $(tr -s ' ' < /proc/asound/cards | tr '\n' ' ')"

  vin=(-f v4l2 -thread_queue_size 1024 -i "$dev")
  case "$asrc" in
    alsa:*) ain=(-f alsa -thread_queue_size 1024 -sample_rate 48000 -channels 2 -i "hw:CARD=${asrc#alsa:}") ;;
    *)      ain=(-f pulse -thread_queue_size 1024 -sample_rate 48000 -channels 2 -i "$asrc") ;;
  esac
  vdesc="$dev input $idx ($VHS_INPUT)"; adesc="$asrc"
fi

# --- preview ------------------------------------------------------------------
tmp=$(mktemp -d); fifo="$tmp/preview.nut"
tee_out="[f=matroska]$base.mkv"
ffplay_pid=""
if [ -z "${VHS_NO_PREVIEW:-}" ]; then
  mkfifo "$fifo"
  ffplay -hide_banner -loglevel error -window_title "VHS preview — $name (closing this does NOT stop recording)" \
    -fflags nobuffer -framedrop -i "$fifo" &
  ffplay_pid=$!
  # onfail=ignore: closing the preview must never end the recording.
  tee_out="$tee_out|[f=nut:onfail=ignore]$fifo"
fi
trap '' PIPE   # a vanished preview reader must not SIGPIPE the recorder

# --- record -------------------------------------------------------------------
echo "Recording '$name'  video: $vdesc  audio: $adesc"
echo "Press q in THIS window to stop early. It also stops by itself at end of tape."
start=$(date +%s)
ffin=/dev/null; [ -t 0 ] && ffin=/dev/tty
ffmpeg -hide_banner -nostats -loglevel warning -y -progress "$tmp/progress" \
  "${vin[@]}" "${ain[@]}" \
  -filter_complex "[0:v]split=2[rec][an];[an]fps=1,scale=180:-2,signalstats,metadata=mode=print:direct=1:file=$base.stats[anout]" \
  -map '[rec]' -map 1:a -fps_mode cfr -r 30000/1001 \
    -c:v ffv1 -level 3 -g 1 -slices 16 -slicecrc 1 -pix_fmt yuv422p \
    -c:a flac -t "$VHS_MAX_SECS" \
    -f tee "$tee_out" \
  -map '[anout]' -t "$VHS_MAX_SECS" -f null - \
  < "$ffin" 2> "$base.capture.log" &
ff=$!
# ffmpeg shares this process group, so Ctrl+C in the window (or `timeout`)
# already delivers SIGINT to it. Forwarding it as well makes TWO signals, and on
# the second ffmpeg abandons the file without writing its trailer (seen on marcus
# 2026-12-07). So INT is only noted here; the script keeps going and still writes
# the summary. TERM aimed at the script alone is forwarded once.
stopped_by_signal=""
# From here on it is bookkeeping around a running recorder. Ctrl+C also kills
# whatever short command is in flight (sleep, awk), and errexit would turn that
# into the script quitting before it writes the summary — so check explicitly.
set +e
trap 'stopped_by_signal=1' INT
trap 'stopped_by_signal=1; kill -INT "$ff" 2>/dev/null' TERM

# --- watcher: end of tape / stall ----------------------------------------------
reason=""; content_end=""
while kill -0 "$ff" 2>/dev/null; do
  sleep 5
  [ -z "$stopped_by_signal" ] || break   # already stopping; never send a second signal
  el=$(( $(date +%s) - start )); printf "\r  recording: %dh%02dm%02ds  " $((el/3600)) $((el%3600/60)) $((el%60))
  [ -s "$base.stats" ] || { [ $(( $(date +%s) - start )) -gt "$VHS_STALL_SECS" ] && { reason="no frames from the stick"; kill -INT "$ff"; }; continue; }
  # Flat frame = every plane's high/low spread is tiny (blue or black VCR background).
  read -r last_t flat_since < <(awk '
    /^frame:/ { split($3, a, ":"); t = a[2]; next }
    { split($0, kv, "="); v[kv[1]] = kv[2] }
    /lavfi.signalstats.VHIGH=/ {
      flat = (v["lavfi.signalstats.YHIGH"] - v["lavfi.signalstats.YLOW"] < 12) &&
             (v["lavfi.signalstats.UHIGH"] - v["lavfi.signalstats.ULOW"] < 12) &&
             (v["lavfi.signalstats.VHIGH"] - v["lavfi.signalstats.VLOW"] < 12)
      if (flat) { if (since == "") since = t } else since = ""
      last = t
    }
    END { print (last == "" ? 0 : last), (since == "" ? "-" : since) }' "$base.stats")
  if [ "$(( $(date +%s) - $(stat -c %Y "$base.stats") ))" -gt "$VHS_STALL_SECS" ]; then
    reason="the stick stopped delivering frames"; kill -INT "$ff"; break
  fi
  if [ "$flat_since" != - ] && awk -v a="$last_t" -v b="$flat_since" -v s="$VHS_BLANK_SECS" 'BEGIN{exit !(a-b >= s)}'; then
    reason="end of tape (flat screen for ${VHS_BLANK_SECS}s)"; content_end=$flat_since
    kill -INT "$ff"; break
  fi
done
rc=0
while :; do
  # A trapped signal makes `wait` return early while ffmpeg is still finishing.
  if wait "$ff"; then rc=0; else rc=$?; fi
  kill -0 "$ff" 2>/dev/null || break
done
if [ -n "$ffplay_pid" ]; then kill "$ffplay_pid" 2>/dev/null || true; fi
dup=$(grep -o 'dup_frames=[0-9]*' "$tmp/progress" 2>/dev/null | tail -1 | cut -d= -f2 || true)
drop=$(grep -o 'drop_frames=[0-9]*' "$tmp/progress" 2>/dev/null | tail -1 | cut -d= -f2 || true)
rm -rf "$tmp"
[ -n "$reason" ] || { [ $(( $(date +%s) - start )) -ge "$VHS_MAX_SECS" ] && reason="hit the ${VHS_MAX_SECS}s limit" || reason="stopped by hand"; }

# ffmpeg exits 255 when stopped with SIGINT (our normal stop); the file is still finalized.
[ -s "$base.mkv" ] || die "no file was written — see $base.capture.log"
dur=$(ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$base.mkv" | cut -d. -f1)
case "$dur" in ""|*[!0-9]*) dur=0 ;; esac   # N/A if the file was not finalized
size=$(du -h "$base.mkv" | cut -f1)
cat > "$base.json" <<EOF
{"tape": "$name", "file": "$name.mkv", "duration_s": $dur, "content_end_s": ${content_end:-null},
 "dup_frames": ${dup:-null}, "drop_frames": ${drop:-null}, "ffmpeg_exit": $rc,
 "stopped": "$reason", "video": "$vdesc", "audio": "$adesc", "captured": "$(date -Is)"}
EOF
hm=$(printf '%dh%02dm' $((dur / 3600)) $((dur % 3600 / 60)))
msg="$name: $hm, $size, ${dup:-?} duplicated frames — $reason"
echo; echo "$msg"
timeout 5 notify-send "VHS capture finished" "$msg" 2>/dev/null || true
if [ -t 0 ] && [ -z "${VHS_TEST:-}" ]; then read -r -p "Press Enter to close." _; fi
