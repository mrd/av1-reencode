#!/usr/bin/env bash
# Re-encode MP4 files to AV1 or HEVC to save space.
# Encoder priority: av1_vaapi → hevc_vaapi → hevc_vulkan → libx265 (software)
#
# Usage:
#   ./av1-reencode.sh [OPTIONS] [FILE_OR_DIR ...]
#
# Options:
#   -q, --quality N    Quality (default: 120 for AV1 [0=lossless,255=worst], 28 for HEVC [0=lossless,51=worst])
#   -p, --preset NAME  libx265 preset for software encode (default: medium)
#   -s, --suffix SUF   Output suffix appended before .mp4 (default: auto: .av1 or .hevc)
#   -o, --outdir DIR   Write outputs to DIR instead of alongside source files
#   -a, --audio-br BR  Audio bitrate, e.g. 128k (default: copy source audio)
#   -r, --replace      Replace source file if output is smaller
#   --newer            Re-encode when the source is newer than an existing output
#   --force            Overwrite existing outputs regardless of age
#   -n, --dry-run      Print what would be done without encoding
#   --hevc             Force HEVC instead of AV1
#   -h, --help         Show this help
#
# GPL-3.0-or-later. Copyright (C) 2026 Matthew Danish.

# Copyright (C) 2026 Matthew Danish
#
# This program is free software: you can redistribute it and/or modify it under
# the terms of the GNU General Public License as published by the Free Software
# Foundation, either version 3 of the License, or (at your option) any later
# version.
#
# This program is distributed in the hope that it will be useful, but WITHOUT ANY
# WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A
# PARTICULAR PURPOSE. See the GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License along with
# this program. If not, see <https://www.gnu.org/licenses/>.

set -euo pipefail

# ── Defaults ──────────────────────────────────────────────────────────────────
QUALITY=""          # set after encoder detection if not overridden
PRESET=medium
SUFFIX=""           # auto
SUFFIX_SET=false
OUTDIR=""
AUDIO_BR=""         # empty = copy
REPLACE=false
NEWER=false
FORCE=false
DRY_RUN=false
FORCE_HEVC=false
VAAPI_DEVICE="/dev/dri/renderD128"
INPUTS=()

# ── Colours ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

log()  { echo -e "${CYAN}[reencode]${RESET} $*"; }
ok()   { echo -e "${GREEN}[ok]${RESET}      $*"; }
warn() { echo -e "${YELLOW}[warn]${RESET}    $*"; }
err()  { echo -e "${RED}[error]${RESET}   $*" >&2; }

human_size() { du -sh "$1" 2>/dev/null | cut -f1; }

# ── Argument parsing ──────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
    case "$1" in
        -q|--quality)  QUALITY="$2";   shift 2 ;;
        -p|--preset)   PRESET="$2";    shift 2 ;;
        -s|--suffix)   SUFFIX="$2"; SUFFIX_SET=true; shift 2 ;;
        -o|--outdir)   OUTDIR="$2";    shift 2 ;;
        -a|--audio-br) AUDIO_BR="$2";  shift 2 ;;
        -r|--replace)  REPLACE=true;   shift   ;;
        --newer)       NEWER=true;     shift   ;;
        --force)       FORCE=true;     shift   ;;
        -n|--dry-run)  DRY_RUN=true;   shift   ;;
        --hevc)        FORCE_HEVC=true; shift  ;;
        -h|--help)
            sed -n '3,21p' "$0" | sed 's/^# \?//'
            exit 0 ;;
        -*)  err "Unknown option: $1"; exit 1 ;;
        *)   INPUTS+=("$1"); shift ;;
    esac
done

# Default to current directory
[[ ${#INPUTS[@]} -eq 0 ]] && INPUTS=(".")

# ── Dependency check ──────────────────────────────────────────────────────────
if ! command -v ffmpeg &>/dev/null; then
    err "ffmpeg not found. Install with: sudo apt install ffmpeg"
    exit 1
fi

# ── Detect encoding method ────────────────────────────────────────────────────
_ENC_LIST=$(ffmpeg -hide_banner -encoders 2>/dev/null)

ENCODE_METHOD=""

if [[ "$FORCE_HEVC" == false ]] && [[ -e "$VAAPI_DEVICE" ]] && echo "$_ENC_LIST" | grep -q av1_vaapi; then
    ENCODE_METHOD="av1_vaapi"
    [[ -z "$QUALITY" ]]  && QUALITY=120   # global_quality: 0=lossless, 255=worst; lower=better quality/larger file
    [[ "$SUFFIX_SET" == false ]]  && SUFFIX=".av1"
    log "Using av1_vaapi (VAAPI hardware, device=${VAAPI_DEVICE})  global_quality=${QUALITY}"
elif [[ -e "$VAAPI_DEVICE" ]] && echo "$_ENC_LIST" | grep -q hevc_vaapi; then
    ENCODE_METHOD="hevc_vaapi"
    [[ -z "$QUALITY" ]]  && QUALITY=28
    [[ "$SUFFIX_SET" == false ]]  && SUFFIX=".hevc"
    log "Using hevc_vaapi (VAAPI hardware, device=${VAAPI_DEVICE})  qp=${QUALITY}"
elif echo "$_ENC_LIST" | grep -q hevc_vulkan; then
    ENCODE_METHOD="hevc_vulkan"
    [[ -z "$QUALITY" ]]  && QUALITY=28
    [[ "$SUFFIX_SET" == false ]]  && SUFFIX=".hevc"
    log "Using hevc_vulkan (Vulkan hardware)  qp=${QUALITY}"
elif echo "$_ENC_LIST" | grep -q libx265; then
    ENCODE_METHOD="libx265"
    [[ -z "$QUALITY" ]]  && QUALITY=28
    [[ "$SUFFIX_SET" == false ]]  && SUFFIX=".hevc"
    log "Using libx265 software encoder  preset=${PRESET}  crf=${QUALITY}"
else
    err "No supported encoder found (av1_vaapi / hevc_vaapi / hevc_vulkan / libx265)."
    err "Install a full ffmpeg: sudo apt install ffmpeg"
    exit 1
fi

# ── Build file list ───────────────────────────────────────────────────────────
# Compute the output path for a given source (shared by the scan and encode loop).
dest_for() {
    local src="$1" base dir
    base=$(basename "$src"); base="${base%.*}"
    dir=$(dirname "$src")
    printf '%s/%s%s.mp4' "${OUTDIR:-$dir}" "$base" "$SUFFIX"
}

# Decide whether to (re)encode a source. Returns 0=process, 1=skip.
#   default   skip if the output already exists
#   --newer   also process when the source is newer than the existing output
#   --force   always process, overwriting any existing output
should_process() {
    local src="$1" dest
    dest="$(dest_for "$src")"
    [[ ! -e "$dest" ]]            && return 0   # no output yet
    [[ "$FORCE" == true ]]        && return 0   # overwrite unconditionally
    [[ "$NEWER" == true && "$src" -nt "$dest" ]] && return 0
    return 1
}

SKIP=0
FILES=()
for input in "${INPUTS[@]}"; do
    if [[ -f "$input" ]]; then
        if ffprobe -v error -select_streams v:0 -show_entries stream=codec_type \
                   -of default=noprint_wrappers=1:nokey=1 "$input" 2>/dev/null | grep -q video; then
            if should_process "$input"; then
                FILES+=("$input")
            else
                warn "Skipping (output up-to-date): $input"
                ((SKIP++)) || true
            fi
        else
            warn "Skipping non-video file: $input"
        fi
    elif [[ -d "$input" ]]; then
        while IFS= read -r -d '' f; do
            # Don't re-ingest our own encodes (they carry the output suffix).
            [[ -n "$SUFFIX" && "$f" == *"${SUFFIX}.mp4" ]] && continue
            # Skip inputs whose output is already up-to-date (see should_process).
            if ! should_process "$f"; then
                warn "Skipping (output up-to-date): $f"
                ((SKIP++)) || true
                continue
            fi
            FILES+=("$f")
        done < <(find "$input" -maxdepth 1 -type f \
                      \( -iname "*.mp4"  -o -iname "*.wmv" -o -iname "*.avi" \
                         -o -iname "*.mkv"  -o -iname "*.mov" -o -iname "*.mpeg" \
                         -o -iname "*.mpg" \) -print0 | sort -z)
    else
        err "Not a file or directory: $input"
    fi
done

if [[ ${#FILES[@]} -eq 0 ]]; then
    if [[ $SKIP -gt 0 ]]; then
        log "Nothing to do — ${SKIP} file(s) already have outputs."
    else
        warn "No video files found (.mp4/.wmv/.avi/.mkv/.mov/.mpeg/.mpg)."
    fi
    exit 0
fi

log "Found ${#FILES[@]} file(s) to process."

# Confirm when input was a directory (skip in dry-run, single-file is fine)
if [[ "$DRY_RUN" == false ]]; then
    DIR_INPUTS=()
    for input in "${INPUTS[@]}"; do
        [[ -d "$input" ]] && DIR_INPUTS+=("$input")
    done
    if [[ ${#DIR_INPUTS[@]} -gt 0 ]]; then
        echo
        for d in "${DIR_INPUTS[@]}"; do
            log "  Directory: ${BOLD}${d}${RESET}"
        done
        printf "${YELLOW}Re-encode all %d file(s)? [y/N]${RESET} " "${#FILES[@]}"
        read -r _reply
        [[ "$_reply" =~ ^[Yy]$ ]] || { log "Aborted."; exit 0; }
    fi
fi
[[ -n "$OUTDIR" ]] && mkdir -p "$OUTDIR"

# ── Audio args ────────────────────────────────────────────────────────────────
# Audio codecs that can be copied straight into an MP4 container. Anything else
# (e.g. wmav2 from a .wmv, vorbis from a .mkv) must be re-encoded — copying it
# makes the muxer reject the header, which can crash ffmpeg mid-pipeline.
MP4_SAFE_AUDIO="aac|mp3|ac3|eac3|alac|opus"

if [[ -n "$AUDIO_BR" ]]; then
    AUDIO_ARGS=(-c:a aac -b:a "$AUDIO_BR")
fi

# Decide per-file whether source audio can be copied into MP4; falls back to AAC.
audio_args_for() {
    local src="$1"
    if [[ -n "$AUDIO_BR" ]]; then
        printf '%s\0' -c:a aac -b:a "$AUDIO_BR"
        return
    fi
    local acodec
    acodec=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name \
                     -of default=noprint_wrappers=1:nokey=1 "$src" 2>/dev/null | head -1)
    if [[ -z "$acodec" ]]; then
        printf '%s\0' -an          # no audio stream
    elif [[ "$acodec" =~ ^($MP4_SAFE_AUDIO)$ ]]; then
        printf '%s\0' -c:a copy
    else
        warn "  Audio '$acodec' can't be copied into MP4 — re-encoding to AAC 192k" >&2
        printf '%s\0' -c:a aac -b:a 192k
    fi
}

# ── Encode loop ───────────────────────────────────────────────────────────────
TOTAL_SAVED=0
PASS=0; FAIL=0        # SKIP already accumulated any output-exists skips from the scan

for src in "${FILES[@]}"; do
    dest="$(dest_for "$src")"     # strips any extension (.mp4/.wmv/…), applies SUFFIX + OUTDIR

    src_size=$(stat -c%s "$src" 2>/dev/null || echo 0)

    # ── Sidecar metadata ──────────────────────────────────────────────────────
    META_ARGS=()
    sidecar="${src}.supplemental-metadata.json"
    if [[ -f "$sidecar" ]] && command -v python3 &>/dev/null; then
        _meta=$(python3 - "$sidecar" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
ts  = d.get("photoTakenTime", {}).get("timestamp", "")
lat = d.get("geoData", {}).get("latitude",  0)
lon = d.get("geoData", {}).get("longitude", 0)
alt = d.get("geoData", {}).get("altitude",  0)
if ts:
    from datetime import datetime, timezone
    dt = datetime.fromtimestamp(int(ts), tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    print(f"creation_time={dt}")
if lat or lon:
    # ISO 6709 e.g. +52.2525+000.0183+000/
    print(f"location={lat:+.4f}{lon:+.4f}{alt:+.0f}/")
EOF
        )
        while IFS= read -r line; do
            [[ -n "$line" ]] && META_ARGS+=(-metadata "$line")
        done <<< "$_meta"
        [[ ${#META_ARGS[@]} -gt 0 ]] && log "  Embedding metadata from sidecar"
    fi

    echo
    log "${BOLD}${src}${RESET}  ($(human_size "$src"))"

    # Choose audio handling for this specific source (copy vs. re-encode).
    AUDIO_ARGS=()
    while IFS= read -r -d '' a; do AUDIO_ARGS+=("$a"); done < <(audio_args_for "$src")

    if [[ "$DRY_RUN" == true ]]; then
        log "  → ${dest}  [dry-run, skipping]"
        continue
    fi

    if ! should_process "$src"; then
        warn "  Output up-to-date, skipping: ${dest}"
        ((SKIP++)) || true
        continue
    fi
    # When an output already exists (e.g. --force/--newer, or two sources sharing
    # a name), tell ffmpeg to overwrite instead of prompting.
    OW=(); [[ -e "$dest" ]] && { OW=(-y); warn "  Overwriting existing output: ${dest}"; }

    # Assemble ffmpeg args for a decode mode: "hw" (hardware-decode, fastest) or
    # "sw" (software-decode → hardware-encode). Some VAAPI/Vulkan drivers can't
    # hardware-decode older codecs (e.g. "no support for codec wmv3"), so we fall
    # back to software decode while still encoding on the GPU.
    build_ffmpeg_args() {
        local mode="$1" pre=() vf=""
        case "$ENCODE_METHOD" in
            av1_vaapi|hevc_vaapi)
                if [[ "$mode" == hw ]]; then
                    pre=(-hwaccel vaapi -hwaccel_device "$VAAPI_DEVICE" -hwaccel_output_format vaapi)
                    vf="format=nv12|vaapi,hwupload"
                else
                    pre=(-vaapi_device "$VAAPI_DEVICE")
                    vf="format=nv12,hwupload"
                fi ;;
            hevc_vulkan)
                if [[ "$mode" == hw ]]; then
                    pre=(-hwaccel vulkan -hwaccel_output_format vulkan)
                else
                    pre=(-init_hw_device vulkan=vk -filter_hw_device vk)
                    vf="format=nv12,hwupload"
                fi ;;
        esac

        FFMPEG_ARGS=(-hide_banner -loglevel warning -stats "${OW[@]}" "${pre[@]}" -i "$src")
        [[ -n "$vf" ]] && FFMPEG_ARGS+=(-vf "$vf")
        case "$ENCODE_METHOD" in
            av1_vaapi)   FFMPEG_ARGS+=(-c:v av1_vaapi  -global_quality "$QUALITY") ;;
            hevc_vaapi)  FFMPEG_ARGS+=(-c:v hevc_vaapi -qp "$QUALITY") ;;
            hevc_vulkan) FFMPEG_ARGS+=(-c:v hevc_vulkan -qp "$QUALITY") ;;
            libx265)     FFMPEG_ARGS+=(-c:v libx265 -crf "$QUALITY" -preset "$PRESET" -tag:v hvc1) ;;
        esac
        FFMPEG_ARGS+=("${AUDIO_ARGS[@]}" "${META_ARGS[@]}" -movflags +faststart "$dest")
    }

    build_ffmpeg_args hw
    encode_ok=false
    if ffmpeg "${FFMPEG_ARGS[@]}"; then
        encode_ok=true
    elif [[ "$ENCODE_METHOD" != libx265 ]]; then
        warn "  Hardware decode failed — retrying with software decode…"
        rm -f "$dest"
        build_ffmpeg_args sw
        ffmpeg "${FFMPEG_ARGS[@]}" && encode_ok=true
    fi

    if [[ "$encode_ok" == true ]]; then
        dest_size=$(stat -c%s "$dest" 2>/dev/null || echo 0)
        saved=$(( src_size - dest_size ))
        pct=$(( dest_size * 100 / (src_size + 1) ))

        if [[ $dest_size -ge $src_size ]]; then
            warn "  Output ($(human_size "$dest")) is not smaller than source — keeping both."
        else
            ok "  $(human_size "$src") → $(human_size "$dest")  (${pct}% of original)"
        fi

        TOTAL_SAVED=$(( TOTAL_SAVED + saved ))
        ((PASS++)) || true

        if [[ "$REPLACE" == true && $dest_size -lt $src_size ]]; then
            mv "$dest" "$src"
            ok "  Replaced source with smaller encode."
        fi
    else
        err "  Encoding failed: ${src}"
        rm -f "$dest"
        ((FAIL++)) || true
    fi
done

# ── Summary ───────────────────────────────────────────────────────────────────
echo
echo -e "${BOLD}────── Summary ──────${RESET}"
echo -e "  Encoded : ${PASS}"
echo -e "  Skipped : ${SKIP}"
echo -e "  Failed  : ${FAIL}"
if [[ $TOTAL_SAVED -gt 0 ]]; then
    saved_mb=$(( TOTAL_SAVED / 1024 / 1024 ))
    ok "Total space saved: ~${saved_mb} MB"
fi
