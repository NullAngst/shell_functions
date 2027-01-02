#!/usr/bin/env bash
#
# media_transcode - batch-shrink large video files to HEVC (H.265) MKV
#
# media_transcode_podman: the podman variant of media_transcode. Same
# settings and behaviour, but ffmpeg and ffprobe always run from a podman
# image (lscr.io/linuxserver/ffmpeg by default), so it works on distros whose
# ffmpeg or Mesa leave out HEVC, like openSUSE. Each call is a throwaway
# "podman run --rm" with no network, the GPU passed in, and only the folders
# it works on mounted. Keep it in step with media_transcode.sh: see
# maintenance.md.
#
# Scans a folder tree for large video files and re-encodes them to HEVC,
# optionally downscaling. HDR10, HLG, HDR10+ and Dolby Vision sources are
# tone mapped to SDR BT.709 (libplacebo on the GPU through Vulkan, or zscale +
# tonemap on the CPU), and BT.2020 SDR sources are gamut mapped to BT.709.
# --hdr skip leaves them alone and logs them instead. HDR metadata is never
# passed through: every output is SDR BT.709 or keeps its SDR tags.
#
# Run with no arguments for the interactive settings screen. For unattended
# runs (cron, systemd) pass flags or a saved profile plus --yes. See --help.

# Strict mode and exit would leak into the calling shell, so refuse to be sourced.
(return 0 2>/dev/null) && { printf 'media_transcode: run this as a command, do not source it\n' >&2; return 1; }

set -euo pipefail
# An exported CDPATH can send cd to a different folder of the same name
unset CDPATH

readonly VERSION="19"
readonly PROG=${0##*/}

if [ "${BASH_VERSINFO[0]}" -lt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 4 ]; }; then
    printf '%s\n' "$PROG: bash 4.4 or newer is required." >&2
    exit 1
fi

# ===========================================================================
# Settings. Every key can come from a profile file, a flag or the menu, and
# every key is its own flag: MAX_HEIGHT is --max-height, TEMP_DIR --temp-dir.
# ===========================================================================
SETTING_KEYS=(
    INPUT_DIR LARGER_THAN SKIP_CODECS EXTENSIONS ORDER
    ENCODER QUALITY MAX_HEIGHT BIT_DEPTH LOSSLESS_AUDIO AUDIO_LANGUAGES KEEP_DEFAULT_AUDIO SUBTITLE_LANGUAGES GIVE_UP_AT USE_IF_CLEANED
    HDR TONEMAP_BACKEND TONEMAP_CURVE
    ORIGINALS ARCHIVE_DIR OUTPUT_DIR OUTPUT_SUFFIX TEMP_DIR IN_PROGRESS_DIR
    X265_PRESET X265_PARAMS NVENC_PRESET VAAPI_DEVICE GPU_DECODE NICE
    FFMPEG_CONTAINER
)
INPUT_DIR=""
LARGER_THAN="20"
SKIP_CODECS=""
EXTENSIONS="mkv mp4 m4v avi mov ts m2ts mts webm wmv mpg mpeg"
ORDER="path"
ENCODER="cpu"
QUALITY="15"
MAX_HEIGHT="720"
BIT_DEPTH="8"
LOSSLESS_AUDIO="keep"
AUDIO_LANGUAGES="eng"
KEEP_DEFAULT_AUDIO="yes"
SUBTITLE_LANGUAGES="eng"
GIVE_UP_AT="90"
USE_IF_CLEANED="no"
HDR="tonemap"
TONEMAP_BACKEND="auto"
TONEMAP_CURVE="auto"
ORIGINALS="keep"
ARCHIVE_DIR=""
OUTPUT_DIR=""
OUTPUT_SUFFIX="_shrunk"
TEMP_DIR=""
IN_PROGRESS_DIR=""
X265_PRESET="slow"
X265_PARAMS="strong-intra-smoothing=0:rect=0:aq-mode=1:rd=4:psy-rd=0.75:psy-rdoq=4.0:rdoq-level=1:rskip=2"
NVENC_PRESET="p5"
VAAPI_DEVICE="/dev/dri/renderD128"
GPU_DECODE="auto"
NICE="10"
FFMPEG_CONTAINER="lscr.io/linuxserver/ffmpeg:latest"
readonly TONEMAP_CURVES="auto hable mobius reinhard bt.2390 spline"

# Settings from before version 12. Profiles and flags with these names still
# work: set_setting maps them and the user is told the new name.
LEGACY_AUDIO=""; LEGACY_AUDIO_CODEC=""
USED_OLD_KEYS=0

# --- Runtime options (not saved in profiles) ---
DRY_RUN=0
ASSUME_YES=0
LIMIT=0
PROFILE_NAME="default"
EXPLICIT_PROFILE=0
CONFIG_FILE=""
SAVE_PROFILE=""
# --list-profiles / --show-profile / --edit-profile / --remove-profile
PROFILE_ACTION=""; PROFILE_TARGET=""; PROFILE_FLAG=""
EDIT_MODE=0
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/media_transcode_podman"
LOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/media_transcode_podman"
RUN_LOG="$LOG_DIR/transcode.log"
FFLOG_DIR="$LOG_DIR/ffmpeg-logs"
# Shared with media_transcode on purpose: both use the same locks, so the two
# can run on one library without picking the same file
readonly STATE_DIR_NAME=".media_transcode"
# media_transcode's profiles, copied over the first time this variant runs
BASE_CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/media_transcode"
readonly OLD_STATE_DIR_NAME=".media-transcode"
readonly HDR_LOG_NAME="_HDR_files_to_check.log"
readonly MARKER_TAG="MEDIA_TRANSCODE"

# --- Derived at run time ---
STATE_DIR=""; LOCK_DIR=""; NOGAIN_LIST=""; HDR_LOG=""
MIN_BYTES=0
HAVE_FLOCK=0
NICE_PREFIX=()
# How ffmpeg and ffprobe are run: podman calls, filled by build_ff_cmds.
# ENCODE_FFMPEG has the nice level applied, for the encodes.
FFMPEG=(ffmpeg); FFPROBE=(ffprobe); ENCODE_FFMPEG=()
VIDEO_ENC=(); ATTEMPTS=(); SW_FMT=""; HW_FMT=""
FF_ENCODERS=""; FF_FILTERS=""
# Tone mapping, resolved once per run
TM_BACKEND=""; TM_REASON=""; TM_CURVE=""; TM_STRIP=""
ENC_HDR_ARGS=()
# 1 when libplacebo can't load Vulkan by itself and needs ffmpeg to create
# the device (-init_hw_device vulkan). The linuxserver image's build is one.
LP_DEVICE=0
# How the tone mapping self-test ends: discard frames, or encode them
TM_TEST_OUT=(-f null -)
declare -A CLI_SET=()
declare -A P=()
FILES=(); SIZES=()
TOTAL=0

# --- Per-file state (used by the interrupt handler) ---
CUR_REL=""
CUR_PARTS=()
CLAIM_SRC=""; CLAIM_WIP=""
# The move safe_move is doing right now. A move across filesystems is a copy,
# and if it is cut short this tells the cleanup which half-copy to remove.
MOVE_FROM=""; MOVE_TO=""
LOCK_FD=""; LOCK_FILE=""

# --- Probe results / messages ---
PR_SI=""; PR_VIDX=""; PR_VCODEC=""; PR_W=""; PR_H=""; PR_PIXFMT=""
PR_TRC=""; PR_PRIM=""; PR_SPACE=""; PR_RANGE=""; PR_HDR=""; PR_MARKER=""; PR_DUR_US=0; PR_FPS=""
# PR_KIND: pq | hlg | dv-rpu (Dolby Vision with no HDR10/HLG base layer) |
# gamut (BT.2020 SDR) | unsure (BT.2020 with no transfer tag) | empty for SDR
PR_KIND=""
ORIG_MSG=""; VERIFY_MSG=""
# Per-file HDR decision
HDR_CONVERT=0; HDR_SKIP_WHY=""; TM_VF=""

# --- Counters ---
CNT_DONE=0; CNT_HDR=0; CNT_SKIP=0; CNT_NOGAIN=0; CNT_FAIL=0; CNT_DRY=0; CNT_TM=0
BYTES_IN=0; BYTES_OUT=0
FAILED_FILES=()
STARTED=0; STOP_REQUESTED=0; RUN_T0=0

# ===========================================================================
# Output helpers
# ===========================================================================
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RED=$'\e[31m'; C_GRN=$'\e[32m'; C_YEL=$'\e[33m'; C_CYN=$'\e[36m'
    C_DIM=$'\e[2m'; C_BLD=$'\e[1m'; C_RST=$'\e[0m'
else
    C_RED=""; C_GRN=""; C_YEL=""; C_CYN=""; C_DIM=""; C_BLD=""; C_RST=""
fi

info() { printf '%s\n' "$*"; }
warn() { printf '%sWarning:%s %s\n' "$C_YEL" "$C_RST" "$*" >&2; }
err()  { printf '%sError:%s %s\n' "$C_RED" "$C_RST" "$*" >&2; }
die()  { err "$*"; exit 1; }

log() {
    [ "$DRY_RUN" -ne 0 ] && return 0
    printf '%s [%s] %s\n' "$(date '+%F %T')" "$$" "$*" >> "$RUN_LOG" 2>/dev/null || true
}

rule() { printf '%s\n' "------------------------------------------------------------------------"; }

fmt_size() {
    local b=${1:-0} whole rem=0 u=0
    local units=(B KiB MiB GiB TiB)
    if [ "$b" -lt 0 ]; then printf -- '-'; b=$(( -b )); fi
    whole=$b
    while [ "$whole" -ge 1024 ] && [ "$u" -lt 4 ]; do
        rem=$(( whole % 1024 )); whole=$(( whole / 1024 )); u=$(( u + 1 ))
    done
    if [ "$u" -eq 0 ]; then printf '%d B' "$b"
    else printf '%d.%d %s' "$whole" $(( rem * 10 / 1024 )) "${units[u]}"; fi
}

fmt_hms() {
    local s=${1:-0}
    [ "$s" -lt 0 ] && s=0
    printf '%02d:%02d:%02d' $(( s / 3600 )) $(( s % 3600 / 60 )) $(( s % 60 ))
}

# "123.456789" seconds -> integer microseconds (0 if unparseable)
secs_to_us() {
    local v=${1:-} int frac
    if [[ $v =~ ^([0-9]+)(\.([0-9]+))?$ ]]; then
        int=${BASH_REMATCH[1]}
        frac="${BASH_REMATCH[3]}000000"; frac=${frac:0:6}
        printf '%s\n' "$(( 10#$int * 1000000 + 10#$frac ))"
    else
        printf '%s\n' 0
    fi
}

# LARGER_THAN is a number of GiB, or a number ending in MB for MiB. Both count
# in 1024s, like fmt_size and most file managers. A bare number has always
# meant GiB here, so 4G and 4GB are stored as 4 and old profiles still match.
# Anything that isn't a size comes back as it was, for valid_size to refuse.
norm_size() {
    local v=${1,,} n
    if [[ $v =~ ^[[:space:]]*([0-9]+(\.[0-9]+)?)[[:space:]]*([a-z]*)[[:space:]]*$ ]]; then
        n=${BASH_REMATCH[1]}
        case ${BASH_REMATCH[3]} in
            m|mb|mib)    printf '%sMB' "$n"; return 0 ;;
            ""|g|gb|gib) printf '%s' "$n"; return 0 ;;
        esac
    fi
    printf '%s' "$1"
}

valid_size() { [[ $1 =~ ^[0-9]+(\.[0-9]+)?(MB)?$ ]]; }

# "700MB" -> "700 MiB", "20" -> "20 GiB"
size_label() {
    case $1 in *MB) printf '%s MiB' "${1%MB}" ;; *) printf '%s GiB' "$1" ;; esac
}

size_to_bytes() {
    local unit=1073741824
    case $1 in *MB) unit=1048576 ;; esac
    awk -v n="${1%MB}" -v u="$unit" 'BEGIN { printf "%.0f", n * u }'
}

# ~ and ~/x expansion (no eval), strip trailing slash
expand_path() {
    local p=$1
    # shellcheck disable=SC2088  # comparing against a literal tilde on purpose
    if [[ $p == "~" || $p == "~/"* ]]; then p=$HOME${p:1}; fi
    [ "$p" != "/" ] && p=${p%/}
    printf '%s' "$p"
}

# Escape glob characters so a literal path can be used with find -path
glob_escape() {
    local s=$1
    s=${s//\\/\\\\}; s=${s//\*/\\*}; s=${s//\?/\\?}; s=${s//\[/\\[}
    printf '%s' "$s"
}

path_key() { printf '%s' "$1" | md5sum | cut -c1-16; }

# Free bytes on the filesystem holding $1. df -P is the POSIX one-line-per-
# filesystem format; %.0f keeps awk from switching to exponent notation.
free_bytes() {
    LC_ALL=C df -Pk -- "$1" 2>/dev/null | awk 'NR == 2 { printf "%.0f", $4 * 1024 }' || true
}

# Mount point holding $1, from df -P (fields 6 onward, so spaces survive)
mount_of() {
    LC_ALL=C df -P -- "$1" 2>/dev/null \
        | awk 'NR == 2 { m = $6; for (i = 7; i <= NF; i++) m = m " " $i; print m }' || true
}

# True when a rename between the two paths works without copying, which needs
# the same mount, not just the same filesystem
same_fs() {
    local a b
    a=$(mount_of "$1"); b=$(mount_of "$2")
    [ -n "$a" ] && [ "$a" = "$b" ]
}

# Size in bytes. GNU wc answers -c on a regular file from its metadata
# instead of reading it.
file_size() {
    local n
    n=$(wc -c < "$1" 2>/dev/null) || return 1
    printf '%s' "${n//[[:space:]]/}"
}

# Absolute path with symlinks resolved when it exists, else just made
# absolute. Stands in for GNU realpath -m.
canon_path() {
    local p=$1
    [[ $p == /* ]] || p="$PWD/$p"
    if [ -d "$p" ]; then
        (cd -P -- "$p" && pwd -P)
    else
        printf '%s' "$p"
    fi
}

enc_name() {
    case ${1:-$ENCODER} in
        cpu) printf '%s\n' libx265 ;; nvidia) printf '%s\n' hevc_nvenc ;; vaapi) printf '%s\n' hevc_vaapi ;; *) printf '%s\n' unknown ;;
    esac
}

quality_label() {
    case $ENCODER in cpu) printf '%s\n' CRF ;; nvidia) printf '%s\n' CQ ;; vaapi) printf '%s\n' QP ;; *) printf '%s\n' Q ;; esac
}

# ===========================================================================
# Usage
# ===========================================================================
usage() {
    cat <<EOF
Usage: $PROG [options]

Re-encodes big video files to HEVC (H.265) in MKV to save space, running
ffmpeg from a podman image so GPU encoding works even where the distro's
ffmpeg or Mesa leave out HEVC. With no options it opens a settings screen.
Add --yes to start straight away with the options given (for cron or systemd).

Examples
  Open the settings screen:
    $PROG
  Dry run, list what would be done in ~/Videos:
    $PROG -i ~/Videos -n
  Shrink every file there over $LARGER_THAN GiB and keep the originals:
    $PROG -i ~/Videos --yes
  Files over 4 GiB on an AMD or Intel GPU, at most 1080p, originals moved away:
    $PROG -i /srv/tv --larger-than 4 --encoder vaapi --max-height 1080 \\
        --archive-dir /srv/tv_originals --yes
  Files over 700 MiB, down to 480p:
    $PROG -i ~/Videos --larger-than 700MB --max-height 480 --yes
  Save settings as profile "tv", then run with it from cron:
    $PROG -i /srv/tv --encoder vaapi --save-profile tv
    $PROG --profile tv --yes

Which files
  -i, --input-dir DIR         Folder to scan, subfolders included
      --larger-than SIZE      Only files bigger than this. A plain number is GiB, and MB on
                              the end makes it MiB: 4, 1.5 or 700MB. 0 = every file.
                              Default $LARGER_THAN
      --skip-codecs LIST      Leave files already in these video codecs alone, e.g. hevc,av1
      --extensions LIST       File types to look at. Default:
                              $EXTENSIONS
      --order ORDER           path, largest or smallest first. Default $ORDER
  -l, --limit N               Stop after N files are done

How to encode
  -e, --encoder ENC           cpu (libx265), nvidia (hevc_nvenc) or vaapi (hevc_vaapi, AMD and
                              Intel). Default $ENCODER
  -q, --quality N             0-51, lower = better quality and bigger files. Default $QUALITY.
                              It is CRF on cpu, CQ on nvidia, QP on vaapi, and the same number
                              does not give the same result on each.
      --max-height N          Downscale anything taller than this, e.g. 480, 720 or 1080.
                              0 keeps the resolution. Default $MAX_HEIGHT
      --bit-depth 8|10        Default $BIT_DEPTH
      --lossless-audio WHAT   keep, eac3, aac or opus. Re-encodes TrueHD, DTS-HD MA, FLAC, ALAC
                              and PCM tracks to that codec. Lossy tracks are always copied.
                              Default $LOSSLESS_AUDIO
      --audio-languages LIST  Keep only audio tracks in these languages, comma separated,
                              like eng or eng,fre. Tracks with no language tag are always
                              kept, and if no track is in a listed language, all audio is
                              kept. "" keeps every track. Default $AUDIO_LANGUAGES
      --keep-default-audio yes|no
                              yes keeps the track that plays by default in any language, and
                              it stays the default. no keeps only tracks in the listed
                              languages or with no language tag. All audio is then kept only
                              when that would leave none. Default $KEEP_DEFAULT_AUDIO
      --subtitle-languages LIST
                              The same for subtitles, except that with no match there are
                              no subtitles. "" keeps every track. Default $SUBTITLE_LANGUAGES
      --give-up-at PCT        Stop encoding a file and keep the original once the new file
                              reaches PCT% of the original's size, or once it's on track to:
                              the size is projected at 10% and 25% of the way through.
                              0 = never. Default $GIVE_UP_AT
      --use-if-cleaned yes|no yes: when the language options leave out at least one audio or
                              subtitle track, use the new file at any size below the
                              original's, past --give-up-at too. Files with nothing to
                              leave out still go by --give-up-at. Default $USE_IF_CLEANED

HDR sources (HDR10, HDR10+, HLG, Dolby Vision, BT.2020)
      --hdr WHAT              tonemap: convert them to SDR BT.709
                              skip:    leave them alone, list them in <input dir>/$HDR_LOG_NAME
                              Default $HDR
      --tonemap-backend B     auto:       libplacebo if it starts, else zscale
                              libplacebo: GPU through Vulkan, best quality, the only one that
                                          handles Dolby Vision profile 5
                              zscale:     CPU, no GPU needed
                              Default $TONEMAP_BACKEND
      --tonemap-curve C       auto, hable, mobius, reinhard, bt.2390 or spline. bt.2390 and
                              spline need libplacebo. auto = bt.2390 on libplacebo, mobius on
                              zscale, the two that keep whites brightest. libplacebo's own
                              default and hable come out darker. Default $TONEMAP_CURVE

Where files go
  -o, --output-dir DIR        Write new files here, subfolders mirrored. Default: next to the
                              original
      --output-suffix TEXT    Added to new file names: movie.mp4 becomes movie${OUTPUT_SUFFIX}.mkv.
                              Can be empty unless originals are kept next to the new files.
                              Default "$OUTPUT_SUFFIX"
      --originals WHAT        What happens to an original once its new file checks out:
                              keep, archive (move to --archive-dir) or delete. Default $ORIGINALS
      --archive-dir DIR       Where archived originals go, subfolders mirrored. Giving this
                              sets --originals archive.
      --temp-dir DIR          Write each new file here while it encodes (a fast disk, say),
                              then move it into place
      --in-progress-dir DIR   Move each original here while it encodes, so other programs
                              (Plex, Sonarr) leave it alone. It goes back if the encode fails.

Advanced
      --x265-preset P         ultrafast to placebo. Default $X265_PRESET
      --x265-params P         Extra libx265 options, colon separated. "" for x265's defaults.
      --nvenc-preset P        p1 (fastest) to p7 (best). Default $NVENC_PRESET
      --vaapi-device DEV      Default $VAAPI_DEVICE
      --gpu-decode WHAT       auto: decode on the GPU, retry on the CPU if that fails. off: CPU
                              only. For nvidia and vaapi. Default $GPU_DECODE
      --nice N                CPU priority for ffmpeg, 0 (normal) to 19 (lowest). Default $NICE
      --ffmpeg-container IMAGE
                              Podman image to run ffmpeg and ffprobe from. It needs both at
                              /usr/local/bin. Pulled at the start of each run, so it stays
                              current. Default $FFMPEG_CONTAINER

Profiles
  -p, --profile NAME|FILE     Load profile NAME from $CONFIG_DIR/,
                              or a .conf file by path. default.conf loads by itself when no
                              --profile is given.
      --save-profile NAME     Save the settings from this command line as profile NAME
                              and carry on
      --list-profiles         List saved profiles and the folder each one scans
      --show-profile NAME     Print every setting in profile NAME as a flag, with * where
                              it differs from the built-in default
      --edit-profile NAME     Change a saved profile. With setting flags it changes those,
                              saves and exits: --edit-profile movies --quality 22. With none
                              it opens the settings screen on that profile, and Enter saves.
                              Add -n to see what would change without saving.
      --remove-profile NAME   Remove profile NAME. Asks first, unless --yes is given.
                              In the settings screen the same jobs are on keys: l load,
                              e edit, s save, r remove.

Running
  -n, --dry-run               Show what would happen, change nothing
  -y, --yes                   Start right away, no settings screen. Also what happens when
                              input isn't a terminal.
  -h, --help                  Show this help
  -V, --version               Show the version

Later wins: built-in defaults, then the profile, then flags, then the settings screen.
Every option from "Which files" through "Advanced" except --limit is also a profile
setting: --max-height 1080 is MAX_HEIGHT="1080" in a .conf file.
Long options also take --option=value. Short ones can be grouped, like -ny.

During a run
  Ctrl+C                      Stop now. The half-written file is deleted and an original in
                              the in-progress dir is put back.
  kill <pid>                  Stop now, same as Ctrl+C.
  kill -USR1 <pid>            Finish the current file, then stop.

Files it creates
  <input dir>/$HDR_LOG_NAME
      HDR files that were skipped
  <input dir>/$STATE_DIR_NAME/locks/
      Per-file locks, so several runs can share a folder
  <input dir>/$STATE_DIR_NAME/no-gain.list
      Files that hit --give-up-at. Delete a file's lines to try it again.
      --use-if-cleaned retries the ones it applies to by itself, once. 100%
      after a name means the new file wasn't smaller than the original.
  $LOG_DIR/
      Run log, and ffmpeg logs of failed files
EOF
}

# ===========================================================================
# Profiles
# ===========================================================================
is_setting_key() {
    local k
    for k in "${SETTING_KEYS[@]}"; do [ "$k" = "$1" ] && return 0; done
    return 1
}

# Sets one setting by key. Takes the key names from before version 12 too,
# and returns 1 for a key it doesn't know.
set_setting() {
    local key=$1 val=$2
    case $key in
        SCAN_DIR)       key=INPUT_DIR ;;
        MIN_SIZE_GB)    key=LARGER_THAN ;;
        MAX_OUTPUT_PCT) key=GIVE_UP_AT ;;
        SCRATCH_DIR)    key=TEMP_DIR ;;
        WIP_DIR)        key=IN_PROGRESS_DIR ;;
        HW_DECODE)      key=GPU_DECODE ;;
        HDR_MODE)       key=HDR ;;
        AUDIO)          LEGACY_AUDIO=${val,,}; USED_OLD_KEYS=1; return 0 ;;
        AUDIO_CODEC)    LEGACY_AUDIO_CODEC=${val,,}; USED_OLD_KEYS=1; return 0 ;;
    esac
    is_setting_key "$key" || return 1
    [ "$key" = "$1" ] || USED_OLD_KEYS=1
    printf -v "$key" '%s' "$val"
}

# Old AUDIO=copy|compress plus AUDIO_CODEC=eac3|aac|opus, folded into
# LOSSLESS_AUDIO once a whole profile or command line has been read
fold_legacy_audio() {
    case $LEGACY_AUDIO in
        copy) LOSSLESS_AUDIO=keep ;;
        compress)
            if [ -n "$LEGACY_AUDIO_CODEC" ]; then LOSSLESS_AUDIO=$LEGACY_AUDIO_CODEC
            elif [ "$LOSSLESS_AUDIO" = keep ]; then LOSSLESS_AUDIO=eac3; fi ;;
        *)
            if [ -n "$LEGACY_AUDIO_CODEC" ] && [ "$LOSSLESS_AUDIO" != keep ]; then
                LOSSLESS_AUDIO=$LEGACY_AUDIO_CODEC
            fi ;;
    esac
    LEGACY_AUDIO=""; LEGACY_AUDIO_CODEC=""
    return 0
}

load_config() {
    local file=$1 line key val n=0
    USED_OLD_KEYS=0
    while IFS= read -r line || [ -n "$line" ]; do
        n=$(( n + 1 ))
        line=${line%$'\r'}
        [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
        if [[ $line != *=* ]]; then warn "$file:$n: ignoring malformed line"; continue; fi
        key=${line%%=*}; key=${key//[[:space:]]/}
        val=${line#*=}
        val=${val#"${val%%[![:space:]]*}"}
        val=${val%"${val##*[![:space:]]}"}
        if [[ ${#val} -ge 2 && $val == \"*\" ]]; then val=${val:1:${#val}-2}; fi
        set_setting "$key" "$val" || warn "$file:$n: unknown setting '$key' ignored"
    done < "$file"
    fold_legacy_audio
    if [ "$USED_OLD_KEYS" -ne 0 ]; then
        warn "$file uses setting names from before version 12. They still load. Save the profile again to update it (s in the settings screen, or --save-profile)."
    fi
    return 0
}

save_config() {
    local file=$1 k
    mkdir -p -- "$(dirname -- "$file")" || return 1
    {
        printf '# %s profile, saved %s\n' "$PROG" "$(date '+%F %T')"
        printf '# One KEY="value" per line. Each key is a flag: MAX_HEIGHT is --max-height.\n'
        printf '# See %s --help for what they do.\n' "$PROG"
        for k in "${SETTING_KEYS[@]}"; do printf '%s="%s"\n' "$k" "${!k}"; done
    } > "$file"
}

profile_path() { printf '%s/%s.conf' "$CONFIG_DIR" "$1"; }

valid_profile_name() { [[ $1 =~ ^[A-Za-z0-9._-]+$ && $1 != .* ]]; }

# ===========================================================================
# Command line
# ===========================================================================
# Every setting key is a long option that takes a value (MAX_HEIGHT is
# --max-height). These are the others.
RUN_WITH_VALUE=" limit profile save-profile show-profile edit-profile remove-profile set audio audio-codec "
RUN_FLAGS=" dry-run yes help version list-profiles "

# Flags from before version 12. They still work, with a warning naming the
# new one. "flag=value" means the old flag took no value of its own.
declare -A OLD_FLAGS=(
    [dir]=input-dir [min-size]=larger-than [height]=max-height
    [max-ratio]=give-up-at [scratch]=temp-dir [wip]=in-progress-dir
    [suffix]=output-suffix [output]=output-dir [hw-decode]=gpu-decode
    [config]=profile [archive]=archive-dir
    [delete]=originals=delete [keep]=originals=keep
    [10bit]=bit-depth=10 [8bit]=bit-depth=8
)
declare -A OLD_SHORT=( [d]=input-dir [m]=larger-than [H]=max-height [c]=profile )

flag_to_key() { local k=${1^^}; printf '%s' "${k//-/_}"; }

takes_value() {
    case $RUN_WITH_VALUE in *" $1 "*) return 0 ;; esac
    is_setting_key "$(flag_to_key "$1")"
}

parse_args() {
    local opt name val has_val new key
    OPTIND=1
    while getopts ':i:l:e:q:o:p:nyhVd:m:H:c:-:' opt; do
        if [ "$opt" = "-" ]; then
            name=${OPTARG%%=*}
            [ -n "$name" ] || die "Unknown option: --$OPTARG (see --help)"
            case $OPTARG in
                *=*) val=${OPTARG#*=}; has_val=1 ;;
                *)   val=""; has_val=0 ;;
            esac
            if [ -n "${OLD_FLAGS[$name]+x}" ]; then
                new=${OLD_FLAGS[$name]}
                warn "--$name is now --${new/=/ }. The old name still works for now."
                if [[ $new == *=* ]]; then
                    [ "$has_val" -eq 0 ] || die "Option --$name takes no value."
                    name=${new%%=*}; val=${new#*=}; has_val=1
                else
                    name=$new
                fi
            fi
            if takes_value "$name"; then
                if [ "$has_val" -eq 0 ]; then
                    [ "$OPTIND" -le "$#" ] || die "Option --$name needs a value (see --help)."
                    val=${!OPTIND}
                    OPTIND=$(( OPTIND + 1 ))
                fi
            else
                case $RUN_FLAGS in
                    *" $name "*) [ "$has_val" -eq 0 ] || die "Option --$name takes no value." ;;
                    *) die "Unknown option: --$name (see --help)" ;;
                esac
            fi
        else
            val=${OPTARG:-}
            case $opt in
                i) name="input-dir" ;;  l) name="limit" ;;   e) name="encoder" ;;
                q) name="quality" ;;    o) name="output-dir" ;; p) name="profile" ;;
                n) name="dry-run" ;;    y) name="yes" ;;     h) name="help" ;;  V) name="version" ;;
                d|m|H|c)
                    name=${OLD_SHORT[$opt]}
                    warn "-$opt is now --$name. The old name still works for now." ;;
                :) die "Option -$OPTARG needs a value (see --help)." ;;
                *) die "Unknown option: -$OPTARG (see --help)" ;;
            esac
        fi

        case $name in
            limit)
                [[ $val =~ ^[0-9]+$ ]] || die "--limit needs a whole number."
                LIMIT=$(( 10#$val )) ;;
            profile)
                # A path, or a name in the config dir
                if [[ $val == */* || $val == *.conf ]]; then
                    CONFIG_FILE=$(expand_path "$val")
                    PROFILE_NAME=${CONFIG_FILE##*/}; PROFILE_NAME=${PROFILE_NAME%.conf}
                else
                    valid_profile_name "$val" || die "Invalid profile name: $val"
                    PROFILE_NAME=$val; CONFIG_FILE=""
                fi
                EXPLICIT_PROFILE=1 ;;
            save-profile)
                SAVE_PROFILE=${val%.conf}
                valid_profile_name "$SAVE_PROFILE" || die "Invalid profile name: $val" ;;
            list-profiles|show-profile|edit-profile|remove-profile)
                [ -z "$PROFILE_ACTION" ] || die "Use one of --list-profiles, --show-profile, --edit-profile or --remove-profile at a time."
                PROFILE_ACTION=${name%-profile*}; PROFILE_FLAG=$name
                if [ "$name" != list-profiles ]; then
                    PROFILE_TARGET=${val%.conf}
                    valid_profile_name "$PROFILE_TARGET" || die "Invalid profile name: $val"
                fi ;;
            dry-run)  DRY_RUN=1 ;;
            yes)      ASSUME_YES=1 ;;
            help)     usage; exit 0 ;;
            version)  printf '%s\n' "$PROG version $VERSION"; exit 0 ;;
            audio|audio-codec)
                warn "--$name is replaced by --lossless-audio (keep, eac3, aac or opus). The old name still works for now."
                CLI_SET[$(flag_to_key "$name")]=$val ;;
            set)
                # Older way to set any key; every key has its own flag now
                [[ $val == ?*=* ]] || die "--set expects KEY=VALUE."
                CLI_SET[${val%%=*}]=${val#*=} ;;
            *)
                key=$(flag_to_key "$name")
                CLI_SET[$key]=$val ;;
        esac
    done
    shift $(( OPTIND - 1 ))
    [ "$#" -eq 0 ] || die "Unexpected argument: $1 (see --help)"
    case $PROFILE_ACTION in
        "") ;;
        edit)
            [ "$EXPLICIT_PROFILE" -eq 0 ] || die "--edit-profile loads the profile itself; leave out --profile."
            [ -z "$SAVE_PROFILE" ] || die "--edit-profile saves to the same profile. To copy one under a new name: --profile OLD --save-profile NEW" ;;
        *)
            [ "${#CLI_SET[@]}" -eq 0 ] || die "--$PROFILE_FLAG takes no setting flags. To change a profile, use --edit-profile." ;;
    esac
    return 0
}

# Carry a folder over from its old hyphenated name (the library state dir)
migrate_dir() {
    local old=$1 new=$2
    if [ -d "$old" ] && [ ! -e "$new" ]; then
        mkdir -p -- "$(dirname -- "$new")" 2>/dev/null || true
        mv -- "$old" "$new" 2>/dev/null && info "Moved $old to $new"
    fi
    return 0
}

# The first time this runs, copy media_transcode's profiles over, so ones
# made before this variant existed still load. Copies, since media_transcode
# keeps using its own.
adopt_base_profiles() {
    local f n=0
    [ -e "$CONFIG_DIR" ] && return 0
    [ -d "$BASE_CONFIG_DIR" ] || return 0
    mkdir -p -- "$CONFIG_DIR" || return 0
    for f in "$BASE_CONFIG_DIR"/*.conf; do
        [ -f "$f" ] || continue
        cp -- "$f" "$CONFIG_DIR/" && n=$(( n + 1 ))
    done
    [ "$n" -eq 0 ] || info "Copied $n profile(s) from $BASE_CONFIG_DIR to $CONFIG_DIR"
    return 0
}

resolve_config() {
    local k
    [ -n "$CONFIG_FILE" ] || CONFIG_FILE=$(profile_path "$PROFILE_NAME")
    if [ -f "$CONFIG_FILE" ]; then
        load_config "$CONFIG_FILE"
    elif [ "$EXPLICIT_PROFILE" -ne 0 ]; then
        die "Profile not found: $CONFIG_FILE"
    fi
    apply_cli_settings
}

# Settings from flags, on top of whatever is loaded
apply_cli_settings() {
    local k
    # --archive-dir on its own means "archive the originals there"
    if [ -n "${CLI_SET[ARCHIVE_DIR]:-}" ] && [ -z "${CLI_SET[ORIGINALS]+x}" ]; then
        CLI_SET[ORIGINALS]=archive
    fi
    for k in "${!CLI_SET[@]}"; do
        set_setting "$k" "${CLI_SET[$k]}" || die "--set: unknown setting '$k'."
    done
    fold_legacy_audio
}

# ===========================================================================
# Capability detection
# ===========================================================================
# The folders ffmpeg needs to see inside the container, mounted at the same
# paths. A folder inside another one on the list is covered by its parent.
container_mounts() {
    local d k seen=() vols=()
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        for k in "${seen[@]}"; do
            case $d in "$k"|"$k"/*) continue 2 ;; esac
        done
        seen+=("$d")
        vols+=(-v "$d:$d")
    done < <(printf '%s\n' "$INPUT_DIR" "$OUTPUT_DIR" "$ARCHIVE_DIR" "$TEMP_DIR" "$IN_PROGRESS_DIR" | LC_ALL=C sort -u)
    [ "${#vols[@]}" -eq 0 ] || printf '%s\0' "${vols[@]}"
}

# Fills FFMPEG, FFPROBE and ENCODE_FFMPEG. Every call is a throwaway
# "podman run --rm". The image's own entrypoint is skipped: it
# prints to stdout (which would break -progress and ffprobe parsing) and
# switches users by file owner, which goes wrong under rootless podman.
# keep-groups carries the user's render/video groups in, so the GPU opens.
build_ff_cmds() {
    local base=() mounts=()
    mapfile -t -d '' mounts < <(container_mounts)
    base=(podman run --rm --pull=never --network=none --device /dev/dri --group-add keep-groups "${mounts[@]}")
    FFMPEG=("${base[@]}" --entrypoint /usr/local/bin/ffmpeg "$FFMPEG_CONTAINER")
    FFPROBE=("${base[@]}" --entrypoint /usr/local/bin/ffprobe "$FFMPEG_CONTAINER")
    # nice on the podman client would not reach ffmpeg, so it runs inside
    if [ "$(( 10#$NICE ))" -gt 0 ]; then
        ENCODE_FFMPEG=("${base[@]}" --entrypoint nice "$FFMPEG_CONTAINER" -n "$NICE" /usr/local/bin/ffmpeg)
    else
        ENCODE_FFMPEG=("${FFMPEG[@]}")
    fi
}

# Pull the image once per run so it stays current. If the registry can't be
# reached, an image already on disk is good enough.
prepare_container() {
    [ -n "$FFMPEG_CONTAINER" ] || die "--ffmpeg-container is empty. This variant always runs ffmpeg from podman; for the system's ffmpeg, use media_transcode."
    [[ $FFMPEG_CONTAINER =~ ^[A-Za-z0-9._/:@-]+$ ]] || die "--ffmpeg-container: '$FFMPEG_CONTAINER' is not an image name."
    command -v podman >/dev/null 2>&1 || die "podman is not installed. On openSUSE: sudo zypper in podman crun"
    info "Updating $FFMPEG_CONTAINER ..."
    if ! podman pull -q "$FFMPEG_CONTAINER" >/dev/null 2>&1; then
        podman image exists "$FFMPEG_CONTAINER" 2>/dev/null \
            || die "Could not pull $FFMPEG_CONTAINER and it is not on disk. Check the name and your connection."
        warn "Could not update $FFMPEG_CONTAINER; using the copy on disk."
    fi
}

detect_ffmpeg() {
    prepare_container
    build_ff_cmds
    FF_ENCODERS=$(LC_ALL=C "${FFMPEG[@]}" -hide_banner -encoders 2>/dev/null) || true
    FF_FILTERS=$(LC_ALL=C "${FFMPEG[@]}" -hide_banner -filters 2>/dev/null) || true
    if [ -z "$FF_ENCODERS" ]; then
        die "ffmpeg in $FFMPEG_CONTAINER did not start. Try: podman run --rm --entrypoint /usr/local/bin/ffmpeg $FFMPEG_CONTAINER -version"
    fi
    if command -v flock >/dev/null 2>&1; then HAVE_FLOCK=1; fi
    return 0
}

have_encoder() { awk -v n="$1" '$2 == n { f = 1 } END { exit !f }' <<< "$FF_ENCODERS"; }
have_filter()  { awk -v n="$1" '$2 == n { f = 1 } END { exit !f }' <<< "$FF_FILTERS"; }

render_nodes() {
    local n
    for n in /dev/dri/renderD*; do
        if [ -e "$n" ]; then printf '%s\n' "$n"; fi
    done
    return 0
}

render_vendor() {
    local v
    v=$(cat "/sys/class/drm/${1##*/}/device/vendor" 2>/dev/null || true)
    case $v in
        0x8086) printf '%s\n' Intel ;; 0x1002) printf '%s\n' AMD ;; 0x10de) printf '%s\n' NVIDIA ;; *) printf '%s\n' "${v:-unknown vendor}" ;;
    esac
}

nvidia_present() { [ -e /dev/nvidia0 ] || command -v nvidia-smi >/dev/null 2>&1; }

encoder_status() {
    case $1 in
        cpu)    have_encoder libx265 && printf '%s\n' "available" || printf '%s\n' "not in this ffmpeg build" ;;
        nvidia) if ! have_encoder hevc_nvenc; then printf '%s\n' "not in this ffmpeg build"
                elif nvidia_present; then printf '%s\n' "available"
                else printf '%s\n' "in ffmpeg, but no NVIDIA device found"; fi ;;
        vaapi)  if ! have_encoder hevc_vaapi; then printf '%s\n' "not in this ffmpeg build"
                elif [ -n "$(render_nodes)" ]; then printf '%s\n' "available"
                else printf '%s\n' "in ffmpeg, but no /dev/dri render node found"; fi ;;
    esac
}

# ===========================================================================
# Normalisation and validation
# ===========================================================================
canon_dir_var() {
    local var=$1 v=${!1}
    [ -z "$v" ] && return 0
    v=$(expand_path "$v")
    v=$(canon_path "$v")
    printf -v "$var" '%s' "$v"
}

# "ENG, fre," becomes "eng,fre"
norm_lang_list() {
    local l=${1,,}
    l=${l//[[:space:]]/}
    while [[ $l == *,,* ]]; do l=${l//,,/,}; done
    l=${l#,}; l=${l%,}
    printf '%s' "$l"
}

normalize_settings() {
    local d c out="" exts=() codecs=()
    ENCODER=${ENCODER,,}
    case $ENCODER in amd|intel) ENCODER=vaapi ;; nvenc) ENCODER=nvidia ;; x265|libx265) ENCODER=cpu ;; esac
    ORIGINALS=${ORIGINALS,,}
    case $ORIGINALS in move) ORIGINALS=archive ;; esac
    LOSSLESS_AUDIO=${LOSSLESS_AUDIO,,}
    case $LOSSLESS_AUDIO in copy|none|off) LOSSLESS_AUDIO=keep ;; libopus) LOSSLESS_AUDIO=opus ;; esac
    ORDER=${ORDER,,}
    GPU_DECODE=${GPU_DECODE,,}
    case $GPU_DECODE in on|yes|gpu) GPU_DECODE=auto ;; no|cpu) GPU_DECODE=off ;; esac
    HDR=${HDR,,}; TONEMAP_BACKEND=${TONEMAP_BACKEND,,}; TONEMAP_CURVE=${TONEMAP_CURVE,,}
    case $HDR in tonemapping|tonemapped|convert) HDR=tonemap ;; esac
    case $TONEMAP_BACKEND in placebo|vulkan|gpu) TONEMAP_BACKEND=libplacebo ;; zimg|cpu) TONEMAP_BACKEND=zscale ;; esac
    case $TONEMAP_CURVE in bt2390) TONEMAP_CURVE=bt.2390 ;; esac
    # ffprobe's names for the codecs people usually type differently
    SKIP_CODECS=${SKIP_CODECS,,}; SKIP_CODECS=${SKIP_CODECS// /}
    if [ -n "$SKIP_CODECS" ]; then
        IFS=, read -r -a codecs <<< "$SKIP_CODECS" || true
        for c in "${codecs[@]}"; do
            [ -n "$c" ] || continue
            case $c in h265|x265|hevc) c=hevc ;; x264|avc) c=h264 ;; esac
            out+="${out:+,}$c"
        done
        SKIP_CODECS=$out
    fi
    # "mkv,mp4" and ".mkv .mp4" both become "mkv mp4"
    EXTENSIONS=${EXTENSIONS//,/ }; EXTENSIONS=${EXTENSIONS//./}
    read -r -a exts <<< "$EXTENSIONS" || true
    EXTENSIONS="${exts[*]}"
    LARGER_THAN=$(norm_size "$LARGER_THAN")
    MAX_HEIGHT=${MAX_HEIGHT%[pP]}
    AUDIO_LANGUAGES=$(norm_lang_list "$AUDIO_LANGUAGES")
    SUBTITLE_LANGUAGES=$(norm_lang_list "$SUBTITLE_LANGUAGES")
    KEEP_DEFAULT_AUDIO=${KEEP_DEFAULT_AUDIO,,}
    case $KEEP_DEFAULT_AUDIO in y|on|true|1) KEEP_DEFAULT_AUDIO=yes ;; n|off|false|0) KEEP_DEFAULT_AUDIO=no ;; esac
    GIVE_UP_AT=${GIVE_UP_AT%\%}
    USE_IF_CLEANED=${USE_IF_CLEANED,,}
    case $USE_IF_CLEANED in y|on|true|1) USE_IF_CLEANED=yes ;; n|off|false|0) USE_IF_CLEANED=no ;; esac
    for d in INPUT_DIR ARCHIVE_DIR OUTPUT_DIR TEMP_DIR IN_PROGRESS_DIR; do canon_dir_var "$d"; done
    # An output dir equal to the input dir is the same as "next to the original"
    if [ -n "$OUTPUT_DIR" ] && [ "$OUTPUT_DIR" = "$INPUT_DIR" ]; then OUTPUT_DIR=""; fi
    return 0
}

VALIDATION_ERRORS=()
verr() { VALIDATION_ERRORS+=("$*"); }

check_dir() {
    local label=$1 p=$2
    if [ ! -d "$p" ]; then verr "$label: does not exist: $p"; return 1; fi
    if [ ! -r "$p" ] || [ ! -x "$p" ]; then verr "$label: not readable: $p"; return 1; fi
    if [ "$DRY_RUN" -eq 0 ] && [ ! -w "$p" ]; then verr "$label: not writable: $p"; return 1; fi
    return 0
}

is_int_range() { [[ $1 =~ ^[0-9]+$ ]] && [ "$(( 10#$1 ))" -ge "$2" ] && [ "$(( 10#$1 ))" -le "$3" ]; }

# Each message starts with the menu label and the flag, so it reads the
# same from the settings screen and from cron
validate_settings() {
    VALIDATION_ERRORS=()
    if [ -z "$INPUT_DIR" ]; then verr "Input dir (--input-dir): not set."
    else check_dir "Input dir (--input-dir)" "$INPUT_DIR"; fi

    valid_size "$LARGER_THAN" || verr "Larger than (--larger-than): needs a number of GiB, like 20 or 1.5, or a size in MB, like 700MB."

    case $ENCODER in
        cpu|nvidia|vaapi) have_encoder "$(enc_name)" || verr "Encoder (--encoder): $(enc_name) is not in this ffmpeg build." ;;
        *) verr "Encoder (--encoder): cpu, nvidia or vaapi, not '$ENCODER'." ;;
    esac
    if [ "$ENCODER" = vaapi ] && [ ! -e "$VAAPI_DEVICE" ]; then verr "VAAPI device (--vaapi-device): $VAAPI_DEVICE not found."; fi

    is_int_range "$QUALITY" 0 51 || verr "Quality (--quality): a whole number from 0 to 51."
    if ! [[ $MAX_HEIGHT =~ ^[0-9]+$ ]] || { [ "$(( 10#$MAX_HEIGHT ))" -ne 0 ] && [ "$(( 10#$MAX_HEIGHT ))" -lt 120 ]; }; then
        verr "Max height (--max-height): 0 to keep the resolution, or a height like 480, 720 or 1080."
    fi
    [ "$BIT_DEPTH" = 8 ] || [ "$BIT_DEPTH" = 10 ] || verr "Bit depth (--bit-depth): 8 or 10."
    case $LOSSLESS_AUDIO in
        keep|eac3|aac) ;;
        opus) have_encoder libopus || verr "Lossless audio (--lossless-audio): opus needs libopus, which this ffmpeg lacks." ;;
        *) verr "Lossless audio (--lossless-audio): keep, eac3, aac or opus." ;;
    esac
    is_int_range "$GIVE_UP_AT" 0 100 || verr "Give up at (--give-up-at): a percentage from 0 to 100."
    case $USE_IF_CLEANED in yes|no) ;; *) verr "Give up at (--use-if-cleaned): yes or no." ;; esac
    [[ $AUDIO_LANGUAGES =~ ^[a-z,-]*$ ]] || verr "Languages (--audio-languages): language codes separated by commas, like eng or eng,fre."
    case $KEEP_DEFAULT_AUDIO in yes|no) ;; *) verr "Languages (--keep-default-audio): yes or no." ;; esac
    [[ $SUBTITLE_LANGUAGES =~ ^[a-z,-]*$ ]] || verr "Languages (--subtitle-languages): language codes separated by commas, like eng."

    case $ORIGINALS in
        archive)
            if [ -z "$ARCHIVE_DIR" ]; then verr "Originals (--originals): set to archive, but there is no archive dir (--archive-dir)."
            elif check_dir "Archive dir (--archive-dir)" "$ARCHIVE_DIR" && [ "$ARCHIVE_DIR" = "$INPUT_DIR" ]; then
                verr "Archive dir (--archive-dir): cannot be the input dir."
            fi ;;
        delete) ;;
        keep)
            if [ -z "$OUTPUT_SUFFIX" ] && [ -z "$OUTPUT_DIR" ]; then
                verr "Originals (--originals): keeping them next to the new files needs an output suffix (--output-suffix) or an output dir (--output-dir), or a new .mkv would overwrite its original."
            fi ;;
        *) verr "Originals (--originals): keep, archive or delete." ;;
    esac

    [ -n "$OUTPUT_DIR" ] && check_dir "Output dir (--output-dir)" "$OUTPUT_DIR"
    [[ $OUTPUT_SUFFIX =~ ^[A-Za-z0-9._\ -]*$ ]] || verr "Output suffix (--output-suffix): letters, digits, space, '.', '_' and '-' only."
    [ -n "$TEMP_DIR" ] && check_dir "Temp dir (--temp-dir)" "$TEMP_DIR"
    if [ -n "$IN_PROGRESS_DIR" ]; then
        check_dir "In-progress dir (--in-progress-dir)" "$IN_PROGRESS_DIR" && [ "$IN_PROGRESS_DIR" = "$INPUT_DIR" ] \
            && verr "In-progress dir (--in-progress-dir): cannot be the input dir."
    fi
    [[ $SKIP_CODECS =~ ^[a-z0-9_,]*$ ]] || verr "Skip codecs (--skip-codecs): a comma-separated list like hevc,av1."
    case $ORDER in path|largest|smallest) ;; *) verr "Order (--order): path, largest or smallest." ;; esac
    case $GPU_DECODE in auto|off) ;; *) verr "GPU decode (--gpu-decode): auto or off." ;; esac
    is_int_range "$NICE" 0 19 || verr "Nice (--nice): 0 to 19."
    case $HDR in tonemap|skip) ;; *) verr "HDR (--hdr): tonemap or skip." ;; esac
    case $TONEMAP_BACKEND in
        auto) ;;
        libplacebo) have_filter libplacebo || verr "Tone map backend (--tonemap-backend): this ffmpeg has no libplacebo filter." ;;
        zscale) { have_filter zscale && have_filter tonemap; } || verr "Tone map backend (--tonemap-backend): this ffmpeg lacks the zscale or tonemap filter (needs libzimg)." ;;
        *) verr "Tone map backend (--tonemap-backend): auto, libplacebo or zscale." ;;
    esac
    case " $TONEMAP_CURVES " in
        *" $TONEMAP_CURVE "*)
            if [ "$TONEMAP_BACKEND" = zscale ]; then
                case $TONEMAP_CURVE in bt.2390|spline) verr "Tone map curve (--tonemap-curve): $TONEMAP_CURVE needs libplacebo; zscale has hable, mobius and reinhard." ;; esac
            fi ;;
        *) verr "Tone map curve (--tonemap-curve): one of $TONEMAP_CURVES." ;;
    esac
    case $X265_PRESET in
        ultrafast|superfast|veryfast|faster|fast|medium|slow|slower|veryslow|placebo) ;;
        *) verr "x265 preset (--x265-preset): '$X265_PRESET' is not a preset." ;;
    esac
    [[ $NVENC_PRESET =~ ^[a-z0-9]+$ ]] || verr "NVENC preset (--nvenc-preset): '$NVENC_PRESET' is not a preset."
    [[ $X265_PARAMS =~ ^[A-Za-z0-9=:._,+-]*$ ]] || verr "x265 params (--x265-params): unexpected characters."
    [[ $EXTENSIONS =~ ^[A-Za-z0-9\ ]+$ && $EXTENSIONS =~ [A-Za-z0-9] ]] || verr "Extensions (--extensions): a list like 'mkv mp4'."
    if [ -z "$FFMPEG_CONTAINER" ]; then
        verr "ffmpeg container (--ffmpeg-container): this variant always runs ffmpeg from podman, so it needs an image. For the system's ffmpeg, use media_transcode."
    else
        [[ $FFMPEG_CONTAINER =~ ^[A-Za-z0-9._/:@-]+$ ]] || verr "ffmpeg container (--ffmpeg-container): '$FFMPEG_CONTAINER' is not an image name."
        # podman -v splits on ':'
        local d
        for d in "$INPUT_DIR" "$OUTPUT_DIR" "$ARCHIVE_DIR" "$TEMP_DIR" "$IN_PROGRESS_DIR"; do
            case $d in *:*) verr "ffmpeg container (--ffmpeg-container): folder names with ':' can't be mounted: $d" ;; esac
        done
    fi
    [ "${#VALIDATION_ERRORS[@]}" -eq 0 ]
}

# ===========================================================================
# Interactive settings screen
# ===========================================================================
REPLY_VAL=""
MENU_MSG=""

ask_yes_no() {
    local prompt=$1 default=$2 response
    if [ "$default" = Y ]; then read -r -p "$prompt (Y/n): " response || return 1
    else read -r -p "$prompt (y/N): " response || return 1; fi
    response=${response:-$default}
    [[ $response =~ ^[Yy] ]]
}

prompt_text() {
    local label=$1 cur=${2-}
    read -e -r -p "  $label: " -i "$cur" REPLY_VAL || return 1
}

prompt_choice() {
    local label=$1 cur=$2 v o
    shift 2
    while true; do
        read -e -r -p "  $label [$(IFS=/; printf '%s' "$*")]: " -i "$cur" v || return 1
        v=${v,,}
        for o in "$@"; do [ "$v" = "$o" ] && { REPLY_VAL=$v; return 0; }; done
        printf '%s\n' "  Please enter one of: $*"
    done
}

prompt_int() {
    local label=$1 cur=$2 lo=$3 hi=$4 v
    while true; do
        read -e -r -p "  $label: " -i "$cur" v || return 1
        v=${v%[pP%]}
        if is_int_range "$v" "$lo" "$hi"; then REPLY_VAL=$((10#$v)); return 0; fi
        printf '%s\n' "  Please enter a whole number from $lo to $hi."
    done
}

prompt_dir() {
    local label=$1 cur=$2 allow_empty=${3:-0} v
    while true; do
        read -e -r -p "  $label: " -i "$cur" v || return 1
        v=$(expand_path "$v")
        if [ -z "$v" ]; then
            if [ "$allow_empty" -ne 0 ]; then REPLY_VAL=""; return 0; fi
            printf '%s\n' "  A directory is required."; continue
        fi
        if [ ! -d "$v" ]; then
            if ask_yes_no "  '$v' does not exist. Create it?" N; then
                mkdir -p -- "$v" || { printf '%s\n' "  Could not create it."; continue; }
            else
                continue
            fi
        fi
        REPLY_VAL=$(cd -P -- "$v" && pwd -P)
        return 0
    done
}

opt_or_none() {
    if [ -n "$1" ]; then printf '%s' "$1"; else printf '%s(%s)%s' "$C_DIM" "${2:-none}" "$C_RST"; fi
}

desc_encoder() {
    case $ENCODER in
        cpu)    printf 'cpu     libx265, preset %s' "$X265_PRESET" ;;
        nvidia) printf 'nvidia  hevc_nvenc, preset %s' "$NVENC_PRESET" ;;
        vaapi)  printf 'vaapi   hevc_vaapi on %s (%s)' "$VAAPI_DEVICE" "$(render_vendor "$VAAPI_DEVICE")" ;;
        *)      printf '%s%s (invalid)%s' "$C_RED" "$ENCODER" "$C_RST" ;;
    esac
    local st; st=$(encoder_status "$ENCODER" 2>/dev/null)
    [ -n "$st" ] && [ "$st" != available ] && printf '  %s[%s]%s' "$C_YEL" "$st" "$C_RST"
    [ "$ENCODER" != cpu ] && [ "$GPU_DECODE" = off ] && printf ', CPU decode'
    return 0
}

desc_order() {
    case $ORDER in
        largest)  printf 'largest first' ;;
        smallest) printf 'smallest first' ;;
        *)        printf 'by path' ;;
    esac
}

desc_languages() {
    if [ -z "$AUDIO_LANGUAGES" ] && [ -z "$SUBTITLE_LANGUAGES" ]; then
        printf 'all tracks kept'
    else
        local audio=${AUDIO_LANGUAGES:-all}
        if [ -n "$AUDIO_LANGUAGES" ]; then
            if [ "$KEEP_DEFAULT_AUDIO" = yes ]; then audio+=" + default track"; else audio+=" only"; fi
        fi
        printf 'audio %s, subtitles %s' "$audio" "${SUBTITLE_LANGUAGES:-all}"
    fi
}

desc_audio() {
    if [ "$LOSSLESS_AUDIO" = keep ]; then
        printf 'keep, lossless tracks are copied as is'
    else
        printf 're-encode lossless tracks to %s, copy the rest' "${LOSSLESS_AUDIO^^}"
    fi
}

desc_give_up() {
    if is_int_range "$GIVE_UP_AT" 1 100; then
        printf '%s%%, keep the original if the new file gets, or is on track to get, that big' "$GIVE_UP_AT"
        [ "$USE_IF_CLEANED" = no ] || printf ' (100%% if tracks are left out)'
    else
        printf 'never, always finish the encode'
    fi
}

desc_hdr() {
    if [ "$HDR" = skip ]; then
        printf 'skip, list them in %s' "$HDR_LOG_NAME"
    else
        printf 'tonemap to SDR BT.709, backend %s, curve %s' "$TONEMAP_BACKEND" "$TONEMAP_CURVE"
    fi
}

desc_originals() {
    case $ORIGINALS in
        archive) if [ -n "$ARCHIVE_DIR" ]; then printf 'archive, move them to %s' "$ARCHIVE_DIR"
                 else printf 'archive, %sbut no archive dir is set%s' "$C_RED" "$C_RST"; fi ;;
        delete)  printf '%sdelete%s once the new file checks out' "$C_RED" "$C_RST" ;;
        keep)    printf 'keep, leave them where they are' ;;
        *)       printf '%s%s (invalid)%s' "$C_RED" "$ORIGINALS" "$C_RST" ;;
    esac
}

desc_output() {
    local where=${OUTPUT_DIR:-next to the original}
    printf '%s, named <name>%s.mkv' "$where" "$OUTPUT_SUFFIX"
}

desc_height() {
    if is_int_range "$MAX_HEIGHT" 0 0; then printf 'keep the resolution'
    else printf '%sp, smaller files are not upscaled' "$MAX_HEIGHT"; fi
}

menu_head() { printf ' %s%s%s\n' "$C_BLD" "$1" "$C_RST"; }
menu_item() { printf '  %s%2d%s  %-15s  %s\n' "$C_CYN" "$1" "$C_RST" "$2" "$3"; }

menu_profile_label() {
    if [ "$EDIT_MODE" -ne 0 ]; then printf 'editing profile: %s' "$PROFILE_NAME"
    else printf 'profile: %s' "$PROFILE_NAME"; fi
}

draw_menu() {
    local dry="off"
    [ "$DRY_RUN" -ne 0 ] && dry="${C_YEL}ON${C_RST}"
    [ -t 1 ] && printf '\e[H\e[2J'
    printf '%sMedia Transcode (podman) v%s%s   %s\n' "$C_BLD" "$VERSION" "$C_RST" "$(menu_profile_label)"
    rule
    menu_head "Which files"
    menu_item 1  "Input dir"       "$( [ -n "$INPUT_DIR" ] && printf '%s' "$INPUT_DIR" || printf '%s(not set)%s' "$C_RED" "$C_RST")"
    menu_item 2  "Larger than"     "$(size_label "$LARGER_THAN")"
    menu_item 3  "Skip codecs"     "$(opt_or_none "$SKIP_CODECS")"
    menu_item 4  "Order"           "$(desc_order)"
    menu_head "How to encode"
    menu_item 5  "Encoder"         "$(desc_encoder)"
    menu_item 6  "Quality"         "$(quality_label) $QUALITY  ${C_DIM}(lower = better quality, bigger file)${C_RST}"
    menu_item 7  "Max height"      "$(desc_height)"
    menu_item 8  "Bit depth"       "${BIT_DEPTH}-bit"
    menu_item 9  "Lossless audio"  "$(desc_audio)"
    menu_item 10 "Languages"       "$(desc_languages)"
    menu_item 11 "Give up at"      "$(desc_give_up)"
    menu_item 12 "HDR"             "$(desc_hdr)"
    menu_head "Where files go"
    menu_item 13 "Output"          "$(desc_output)"
    menu_item 14 "Originals"       "$(desc_originals)"
    menu_item 15 "Temp dir"        "$(opt_or_none "$TEMP_DIR" "none, encode straight into the output folder")"
    menu_item 16 "In-progress dir" "$(opt_or_none "$IN_PROGRESS_DIR" "none, originals stay put while encoding")"
    menu_item 17 "Advanced"        "presets, x265 params, GPU decode $GPU_DECODE, nice $NICE, extensions, image ${FFMPEG_CONTAINER##*/}"
    rule
    if [ "$EDIT_MODE" -ne 0 ]; then
        local leave="quit"; [ "$EDIT_MODE" -eq 2 ] && leave="back"
        printf '  %sEnter%s save to %s   %s1-17%s change   %sq%s %s without saving\n' \
            "$C_BLD" "$C_RST" "$PROFILE_NAME" "$C_BLD" "$C_RST" "$C_BLD" "$C_RST" "$leave"
        printf '  %ss%s save as another name\n' "$C_BLD" "$C_RST"
    else
        printf '  %sEnter%s start   %s1-17%s change   %sn%s dry run: %s   %sq%s quit\n' \
            "$C_BLD" "$C_RST" "$C_BLD" "$C_RST" "$C_BLD" "$C_RST" "$dry" "$C_BLD" "$C_RST"
        printf '  Profiles: %sl%s load   %se%s edit   %ss%s save   %sr%s remove\n' \
            "$C_BLD" "$C_RST" "$C_BLD" "$C_RST" "$C_BLD" "$C_RST" "$C_BLD" "$C_RST"
    fi
    if [ -n "$MENU_MSG" ]; then printf '\n%s\n' "$MENU_MSG"; MENU_MSG=""; fi
}

edit_encoder() {
    local e nodes=() n i
    printf '\n'
    for e in cpu nvidia vaapi; do printf '    %-7s %-11s %s\n' "$e" "$(enc_name "$e")" "$(encoder_status "$e")"; done
    prompt_choice "Encoder" "$ENCODER" cpu nvidia vaapi || return 0
    ENCODER=$REPLY_VAL
    if [ "$ENCODER" = vaapi ]; then
        mapfile -t nodes < <(render_nodes)
        if [ "${#nodes[@]}" -gt 1 ]; then
            for i in "${!nodes[@]}"; do n=${nodes[i]}; printf '    %s  %s\n' "$n" "$(render_vendor "$n")"; done
            prompt_text "VAAPI device" "$VAAPI_DEVICE" && VAAPI_DEVICE=$REPLY_VAL
        elif [ "${#nodes[@]}" -eq 1 ]; then
            VAAPI_DEVICE=${nodes[0]}
        fi
    fi
    MENU_MSG="Note: the same quality number gives different results on each encoder. Check item 6."
}

edit_hdr() {
    local curves
    printf '\n'
    printf '%s\n' "    tonemap: HDR10, HLG, HDR10+ and Dolby Vision become SDR BT.709; BT.2020 SDR is gamut mapped"
    printf '%s\n' "    skip:    those files are left alone and listed in $HDR_LOG_NAME"
    prompt_choice "HDR sources" "$HDR" tonemap skip && HDR=$REPLY_VAL
    [ "$HDR" = tonemap ] || return 0
    printf '    libplacebo: %s\n' "$(have_filter libplacebo && printf 'in this ffmpeg (GPU via Vulkan, handles Dolby Vision profile 5)' || printf 'not in this ffmpeg')"
    printf '    zscale:     %s\n' "$( { have_filter zscale && have_filter tonemap; } && printf 'in this ffmpeg (CPU)' || printf 'not in this ffmpeg (needs libzimg)')"
    printf '    auto:       libplacebo if it starts, else zscale\n'
    prompt_choice "Tone map backend" "$TONEMAP_BACKEND" auto libplacebo zscale && TONEMAP_BACKEND=$REPLY_VAL
    curves=$TONEMAP_CURVES
    if [ "$TONEMAP_BACKEND" = zscale ]; then
        curves="auto hable mobius reinhard"
        case $TONEMAP_CURVE in bt.2390|spline) TONEMAP_CURVE=auto ;; esac
    fi
    printf '%s\n' "    auto: bt.2390 on libplacebo, mobius on zscale. Both keep whites close to full brightness."
    printf '%s\n' "    hable: more highlight detail, but darker overall. reinhard: in between."
    # Unquoted on purpose: one choice per word
    # shellcheck disable=SC2086
    prompt_choice "Tone map curve" "$TONEMAP_CURVE" $curves && TONEMAP_CURVE=$REPLY_VAL
    return 0
}

edit_advanced() {
    printf '\n'
    prompt_choice "x265 preset (cpu encoder)" "$X265_PRESET" ultrafast superfast veryfast faster fast medium slow slower veryslow placebo && X265_PRESET=$REPLY_VAL
    prompt_text "x265 params (empty = x265's defaults)" "$X265_PARAMS" && X265_PARAMS=$REPLY_VAL
    prompt_choice "NVENC preset, p1 fastest to p7 best (nvidia encoder)" "$NVENC_PRESET" p1 p2 p3 p4 p5 p6 p7 && NVENC_PRESET=$REPLY_VAL
    prompt_choice "GPU decode, auto falls back to CPU (nvidia and vaapi)" "$GPU_DECODE" auto off && GPU_DECODE=$REPLY_VAL
    prompt_int "Nice for ffmpeg, 0 normal to 19 lowest" "$NICE" 0 19 && NICE=$REPLY_VAL
    prompt_text "File extensions to look at" "$EXTENSIONS" && EXTENSIONS=$REPLY_VAL
    local old=$FFMPEG_CONTAINER
    prompt_text "Podman image to run ffmpeg from" "$FFMPEG_CONTAINER" && [ -n "$REPLY_VAL" ] && FFMPEG_CONTAINER=$REPLY_VAL
    # A different ffmpeg can do different things, so check again
    [ "$FFMPEG_CONTAINER" = "$old" ] || detect_ffmpeg
    return 0
}

edit_item() {
    printf '\n'
    case $1 in
        1)  prompt_dir "Folder to scan, subfolders included" "$INPUT_DIR" && INPUT_DIR=$REPLY_VAL ;;
        2)  while prompt_text "Only files bigger than this, in GiB, or in MB like 700MB (0 = every file)" "$LARGER_THAN"; do
                REPLY_VAL=$(norm_size "$REPLY_VAL")
                valid_size "$REPLY_VAL" && { LARGER_THAN=$REPLY_VAL; break; }
                printf '%s\n' "  Please enter a size like 20, 1.5 or 700MB."
            done ;;
        3)  while prompt_text "Leave files in these video codecs alone, comma separated (e.g. hevc,av1)" "$SKIP_CODECS"; do
                REPLY_VAL=${REPLY_VAL,,}; REPLY_VAL=${REPLY_VAL// /}
                [[ $REPLY_VAL =~ ^[a-z0-9_,]*$ ]] && { SKIP_CODECS=$REPLY_VAL; break; }
                printf '%s\n' "  Use a comma-separated list like hevc,av1."
            done ;;
        4)  prompt_choice "Work through them" "$ORDER" path largest smallest && ORDER=$REPLY_VAL ;;
        5)  edit_encoder ;;
        6)  prompt_int "$(quality_label), 0-51 (lower = better quality, bigger file)" "$QUALITY" 0 51 && QUALITY=$REPLY_VAL ;;
        7)  prompt_int "Downscale anything taller than this, e.g. 480, 720 or 1080 (0 = keep resolution)" "$MAX_HEIGHT" 0 8640 && MAX_HEIGHT=$REPLY_VAL ;;
        8)  prompt_choice "Bit depth" "$BIT_DEPTH" 8 10 && BIT_DEPTH=$REPLY_VAL ;;
        10) printf '%s\n' "    Comma-separated codes like eng or eng,fre. Tracks with no language tag are always kept."
            printf '%s\n' "    If no audio track is in a listed language, all audio is kept. Empty keeps every track."
            while prompt_text "Audio languages to keep" "$AUDIO_LANGUAGES"; do
                REPLY_VAL=$(norm_lang_list "$REPLY_VAL")
                [[ $REPLY_VAL =~ ^[a-z,-]*$ ]] && { AUDIO_LANGUAGES=$REPLY_VAL; break; }
                printf '%s\n' "  Use codes separated by commas, like eng or eng,fre."
            done
            if [ -n "$AUDIO_LANGUAGES" ]; then
                printf '%s\n' "    yes: a Japanese film with an English dub keeps both and still starts in Japanese"
                printf '%s\n' "    no: only the languages above and untagged tracks are kept"
                prompt_choice "Keep the default audio track in any language" "$KEEP_DEFAULT_AUDIO" yes no && KEEP_DEFAULT_AUDIO=$REPLY_VAL
            fi
            while prompt_text "Subtitle languages to keep" "$SUBTITLE_LANGUAGES"; do
                REPLY_VAL=$(norm_lang_list "$REPLY_VAL")
                [[ $REPLY_VAL =~ ^[a-z,-]*$ ]] && { SUBTITLE_LANGUAGES=$REPLY_VAL; break; }
                printf '%s\n' "  Use codes separated by commas, like eng."
            done ;;
        9)  printf '%s\n' "    Lossless tracks are TrueHD, DTS-HD MA, FLAC, ALAC and PCM. Lossy tracks are always copied."
            printf '%s\n' "    keep: copy them too   eac3: widest device support (max 5.1)   aac: plays anywhere   opus: smallest"
            prompt_choice "Lossless audio" "$LOSSLESS_AUDIO" keep eac3 aac opus && LOSSLESS_AUDIO=$REPLY_VAL ;;
        11) prompt_int "Give up and keep the original when the new file reaches this % of its size (0 = never)" "$GIVE_UP_AT" 0 100 && GIVE_UP_AT=$REPLY_VAL
            if is_int_range "$GIVE_UP_AT" 1 99; then
                printf '%s\n' "    yes: a file that loses audio or subtitle tracks to item 10 is used at any size below the original"
                printf '%s\n' "    no: it has to stay under $GIVE_UP_AT% like every other file"
                prompt_choice "Use it anyway if tracks were left out" "$USE_IF_CLEANED" yes no && USE_IF_CLEANED=$REPLY_VAL
            fi ;;
        12) edit_hdr ;;
        13) prompt_dir "Output dir, subfolders mirrored (empty = next to the original)" "$OUTPUT_DIR" 1 && OUTPUT_DIR=$REPLY_VAL
            while prompt_text "Output suffix, added to new file names (may be empty)" "$OUTPUT_SUFFIX"; do
                [[ $REPLY_VAL =~ ^[A-Za-z0-9._\ -]*$ ]] && { OUTPUT_SUFFIX=$REPLY_VAL; break; }
                printf '%s\n' "  Letters, digits, space, '.', '_' and '-' only."
            done ;;
        14) prompt_choice "Once a new file checks out, its original is" "$ORIGINALS" keep archive delete && ORIGINALS=$REPLY_VAL
            [ "$ORIGINALS" = archive ] && prompt_dir "Archive dir, subfolders mirrored" "$ARCHIVE_DIR" && ARCHIVE_DIR=$REPLY_VAL ;;
        15) prompt_dir "Temp dir, new files are written here while encoding (empty = none)" "$TEMP_DIR" 1 && TEMP_DIR=$REPLY_VAL ;;
        16) prompt_dir "In-progress dir, originals wait here while encoding (empty = none)" "$IN_PROGRESS_DIR" 1 && IN_PROGRESS_DIR=$REPLY_VAL ;;
        17) edit_advanced ;;
        *)  MENU_MSG="No item $1." ;;
    esac
    normalize_settings
    # A prompt cut short by Ctrl+D just leaves the setting as it was
    return 0
}

# Enter in the editor: save back to the profile. Problems (a folder that
# isn't mounted right now, say) are shown, and saving anyway is allowed.
menu_save_edit() {
    local e file
    file=$(profile_path "$PROFILE_NAME")
    if ! validate_settings; then
        printf '\n  %sThese would stop a run:%s\n' "$C_YEL" "$C_RST"
        for e in "${VALIDATION_ERRORS[@]}"; do printf '    - %s\n' "$e"; done
        ask_yes_no "  Save '$PROFILE_NAME' anyway?" N || return 1
    fi
    if ! settings_changed; then
        if [ "$EDIT_MODE" -eq 2 ]; then MENU_MSG="No changes to '$PROFILE_NAME'."; else info "No changes to '$PROFILE_NAME'."; fi
        return 0
    fi
    save_config "$file" || { MENU_MSG="${C_RED}Could not write${C_RST} $file"; return 1; }
    if [ "$EDIT_MODE" -eq 2 ]; then
        MENU_MSG="${C_GRN}Saved${C_RST} '$PROFILE_NAME':"$'\n'"$(print_changes)"
    else
        printf '\n'
        print_changes || true
        info "Saved profile '$PROFILE_NAME'."
    fi
    return 0
}

# Lists the saved profiles, numbered, and asks for one by number or name.
# Sets REPLY_VAL to the name. Returns 1 if none is picked.
pick_profile() {
    local prompt=$1 names=() i choice dir
    mapfile -t names < <(profile_names)
    if [ "${#names[@]}" -eq 0 ]; then MENU_MSG="No saved profiles yet. s saves the settings on screen as one."; return 1; fi
    printf '\n'
    for i in "${!names[@]}"; do
        dir=$(profile_input_dir "$(profile_path "${names[i]}")")
        printf '    %s%2d%s  %-20s %s\n' "$C_CYN" "$(( i + 1 ))" "$C_RST" "${names[i]}" "${dir:-(no input dir)}"
    done
    read -e -r -p "  $prompt (number or name, empty to cancel): " choice || return 1
    [ -n "$choice" ] || return 1
    if [[ $choice =~ ^[0-9]+$ ]] && [ "$(( 10#$choice ))" -ge 1 ] && [ "$(( 10#$choice ))" -le "${#names[@]}" ]; then
        REPLY_VAL=${names[$(( 10#$choice - 1 ))]}
    elif [ -f "$(profile_path "${choice%.conf}")" ]; then
        REPLY_VAL=${choice%.conf}
    else
        MENU_MSG="No profile named '$choice'."
        return 1
    fi
}

# Load a profile in the settings screen. It replaces everything on screen,
# flags given on the command line included, starting from the defaults.
menu_load_profile() {
    local old_image=${FFMPEG_CONTAINER:-}
    restore_defaults
    load_config "$(profile_path "$1")" 2>/dev/null
    normalize_settings
    PROFILE_NAME=$1; CONFIG_FILE=$(profile_path "$1")
    # Another ffmpeg can do different things, so check again
    [ "${FFMPEG_CONTAINER:-}" = "$old_image" ] || detect_ffmpeg
    return 0
}

run_menu() {
    local choice name file e
    while true; do
        draw_menu
        read -r -p "> " choice || { printf '\n'; exit 0; }
        case ${choice,,} in
            "")
                if [ "$EDIT_MODE" -ne 0 ]; then
                    menu_save_edit || continue
                    [ "$EDIT_MODE" -eq 2 ] || return 0
                    EDIT_MODE=0
                    continue
                fi
                if validate_settings; then
                    if [ "$ORIGINALS" = delete ] && [ "$DRY_RUN" -eq 0 ]; then
                        ask_yes_no "Originals will be permanently deleted after each verified transcode. Continue?" N || continue
                    fi
                    return 0
                fi
                MENU_MSG="${C_RED}Cannot start yet:${C_RST}"
                for e in "${VALIDATION_ERRORS[@]}"; do MENU_MSG+=$'\n'"  - $e"; done ;;
            s)
                read -e -r -p "  Save as profile name: " -i "$PROFILE_NAME" name || continue
                if ! valid_profile_name "$name"; then MENU_MSG="Invalid profile name '$name'."; continue; fi
                file=$(profile_path "$name")
                if save_config "$file"; then
                    PROFILE_NAME=$name
                    MENU_MSG="${C_GRN}Saved${C_RST} $file"
                    [ "$name" != default ] && MENU_MSG+=$'\n'"Load it with: $PROG --profile $name"
                else
                    MENU_MSG="${C_RED}Could not write${C_RST} $file"
                fi ;;
            n)  [ "$EDIT_MODE" -ne 0 ] || DRY_RUN=$(( 1 - DRY_RUN )) ;;
            l|e|r)
                if [ "$EDIT_MODE" -ne 0 ]; then
                    MENU_MSG="Finish editing '$PROFILE_NAME' first: Enter saves it, q leaves without saving."
                    continue
                fi
                case ${choice,,} in
                    l)  pick_profile "Load which profile" || continue
                        menu_load_profile "$REPLY_VAL"
                        MENU_MSG="Loaded '$REPLY_VAL'. Enter starts a run with it." ;;
                    e)  pick_profile "Edit which profile" || continue
                        menu_load_profile "$REPLY_VAL"
                        take_snapshot
                        EDIT_MODE=2 ;;
                    r)  pick_profile "Remove which profile" || continue
                        name=$REPLY_VAL; file=$(profile_path "$name")
                        ask_yes_no "  Remove profile '$name' ($file)?" N || { MENU_MSG="Kept '$name'."; continue; }
                        if rm -f -- "$file"; then
                            MENU_MSG="Removed '$name'."
                            [ "$name" = "$PROFILE_NAME" ] && MENU_MSG+=" Its settings are still on screen; s saves them again."
                        else
                            MENU_MSG="${C_RED}Could not remove${C_RST} $file"
                        fi ;;
                esac ;;
            q)  if [ "$EDIT_MODE" -eq 2 ]; then
                    if settings_changed; then
                        ask_yes_no "  Leave without saving your changes to '$PROFILE_NAME'?" N || continue
                        restore_snapshot
                        MENU_MSG="Left '$PROFILE_NAME' as it was."
                    fi
                    EDIT_MODE=0
                    continue
                fi
                if [ "$EDIT_MODE" -ne 0 ] && settings_changed; then
                    ask_yes_no "  Quit without saving your changes to '$PROFILE_NAME'?" N || continue
                fi
                exit 0 ;;
            *)  if [[ $choice =~ ^[0-9]+$ ]]; then edit_item "$((10#$choice))"; else MENU_MSG="Unknown choice '$choice'."; fi ;;
        esac
    done
}

# ===========================================================================
# Encoder setup
# ===========================================================================
build_encoder_settings() {
    case $ENCODER in
        cpu)
            VIDEO_ENC=(-c:v libx265 -preset:v "$X265_PRESET" -crf:v "$QUALITY")
            [ -n "$X265_PARAMS" ] && VIDEO_ENC+=(-x265-params:v "$X265_PARAMS")
            if [ "$BIT_DEPTH" -eq 10 ]; then SW_FMT=yuv420p10le; else SW_FMT=yuv420p; fi
            ATTEMPTS=(cpu)
            ;;
        nvidia)
            # -b:v 0 matters: without it NVENC's default 2M target bitrate caps -cq
            VIDEO_ENC=(-c:v hevc_nvenc -preset:v "$NVENC_PRESET" -tune:v hq -rc:v vbr -cq:v "$QUALITY" -b:v 0 -rc-lookahead:v 32)
            if [ "$BIT_DEPTH" -eq 10 ]; then VIDEO_ENC+=(-profile:v main10); HW_FMT=p010le; SW_FMT=p010le
            else HW_FMT=nv12; SW_FMT=nv12; fi
            if [ "$GPU_DECODE" = auto ] && have_filter scale_cuda; then ATTEMPTS=(gpu sw); else ATTEMPTS=(sw); fi
            ;;
        vaapi)
            VIDEO_ENC=(-c:v hevc_vaapi -qp:v "$QUALITY")
            if [ "$BIT_DEPTH" -eq 10 ]; then VIDEO_ENC+=(-profile:v main10); HW_FMT=p010; SW_FMT=p010le
            else HW_FMT=nv12; SW_FMT=nv12; fi
            if [ "$GPU_DECODE" = auto ] && have_filter scale_vaapi; then ATTEMPTS=(gpu sw); else ATTEMPTS=(sw); fi
            ;;
    esac
}

# ===========================================================================
# Tone mapping
# ===========================================================================
# Runs a one-frame PQ test clip through a filter. Catches a libplacebo that
# is compiled in but can't get a Vulkan device, which only shows at run time.
# Sets TM_REASON to ffmpeg's last error line on failure.
# Arguments after the filter go before -i, for hardware devices
tonemap_selftest() {
    local vf=$1 out tmo=()
    shift
    command -v timeout >/dev/null 2>&1 && tmo=(timeout 30)
    if out=$(LC_ALL=C "${tmo[@]}" "${FFMPEG[@]}" -hide_banner -nostdin -v error "$@" \
            -f lavfi -i "color=c=gray:s=64x64:d=0.1,format=yuv420p10le,setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc:range=tv" \
            -vf "$vf" -frames:v 1 "${TM_TEST_OUT[@]}" 2>&1); then
        return 0
    fi
    # The first line naming the filter or Vulkan says the most; ffmpeg's
    # last line is usually a generic "nothing was written"
    TM_REASON=$(printf '%s\n' "$out" | awk '
        { sub(/^\[[^]]* @ [^]]*\] */, "") }
        NF && !first && /libplacebo|[Vv]ulkan|zscale|zimg|tonemap/ { first = $0 }
        NF { last = $0 }
        END { print (first != "" ? first : last) }')
    [ -n "$TM_REASON" ] || TM_REASON="test run failed"
    return 1
}

test_libplacebo() {
    local vf="libplacebo=colorspace=bt709:color_primaries=bt709:color_trc=bt709:range=tv:format=yuv420p" ok=1 why
    LP_DEVICE=0
    have_filter libplacebo || { TM_REASON="this ffmpeg has no libplacebo filter"; return 1; }
    tonemap_selftest "$vf" && return 0
    why=$TM_REASON
    # Some builds can't load Vulkan on their own; hand them ffmpeg's device.
    # That needs libplacebo API 365 or newer with a recent ffmpeg, which sets
    # queue flags older libplacebo refuses (silently, as "Invalid argument").
    if ! tonemap_selftest "$vf" -init_hw_device vulkan=vk -filter_hw_device vk; then
        TM_REASON="on its own: $why; with ffmpeg's Vulkan device: $TM_REASON"
        return 1
    fi
    if [ "$ENCODER" = vaapi ]; then
        # hevc_vaapi needs the frames back on the VAAPI device. hwupload can
        # find it when the Vulkan device was derived from the VAAPI one.
        TM_TEST_OUT=(-c:v hevc_vaapi -f null -)
        tonemap_selftest "$vf,format=nv12,hwupload=derive_device=vaapi" \
            -init_hw_device "vaapi=va:$VAAPI_DEVICE" -init_hw_device vulkan=vk@va -filter_hw_device vk || ok=0
        TM_TEST_OUT=(-f null -)
        if [ "$ok" -eq 0 ]; then
            TM_REASON="it runs, but can't pass frames to hevc_vaapi: $TM_REASON"
            return 1
        fi
    fi
    LP_DEVICE=1
    return 0
}

test_zscale() {
    { have_filter zscale && have_filter tonemap; } || { TM_REASON="this ffmpeg has no zscale/tonemap filter (needs libzimg)"; return 1; }
    tonemap_selftest "zscale=tin=smpte2084:min=bt2020nc:pin=bt2020:rin=tv:t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p"
}

# Picks the backend for this run and builds the pieces every converted file
# shares. Leaves TM_BACKEND empty (with TM_REASON) when nothing works.
resolve_tonemap() {
    local why_pl="" t names=()
    TM_BACKEND=""; TM_REASON=""; TM_CURVE=""; TM_STRIP=""; ENC_HDR_ARGS=()
    [ "$HDR" = tonemap ] || return 0

    case $TONEMAP_BACKEND in
        libplacebo)
            test_libplacebo || die "Tone map backend libplacebo cannot start: $TM_REASON"
            TM_BACKEND=libplacebo ;;
        zscale)
            test_zscale || die "Tone map backend zscale cannot run: $TM_REASON"
            TM_BACKEND=zscale ;;
        auto)
            if test_libplacebo; then
                TM_BACKEND=libplacebo
            else
                why_pl=$TM_REASON
                if test_zscale; then
                    TM_BACKEND=zscale
                    warn "libplacebo is not usable ($why_pl). Tone mapping on the CPU with zscale instead; Dolby Vision profile 5 files will be skipped."
                else
                    TM_REASON="libplacebo: $why_pl; zscale: $TM_REASON"
                    warn "No tone mapping filter works in this ffmpeg ($TM_REASON). HDR files will be skipped and logged."
                    return 0
                fi
            fi ;;
    esac

    TM_CURVE=$TONEMAP_CURVE
    # libplacebo's own default curve put HDR reference white (203 nits) at
    # about 66% of SDR white in testing; bt.2390 puts it at about 85%
    if [ "$TM_BACKEND" = libplacebo ] && [ "$TM_CURVE" = auto ]; then TM_CURVE=bt.2390; fi
    if [ "$TM_BACKEND" = zscale ]; then
        case $TM_CURVE in
            # hable puts HDR reference white (203 nits) at about 75% of SDR
            # white, which looks dim; mobius keeps it at about 90%
            auto) TM_CURVE=mobius ;;
            bt.2390|spline) warn "Curve $TM_CURVE needs libplacebo; using mobius with zscale."; TM_CURVE=mobius ;;
        esac
    fi

    # Drop HDR frame metadata after conversion so no encoder writes HDR SEI
    # into an SDR stream. Only names this ffmpeg's sidedata filter knows are
    # used, since an unknown name stops the whole filter graph.
    if have_filter sidedata; then
        mapfile -t names < <(LC_ALL=C "${FFMPEG[@]}" -hide_banner -h filter=sidedata 2>/dev/null \
            | awk '$1 ~ /^(MASTERING_DISPLAY_METADATA|CONTENT_LIGHT_LEVEL|DYNAMIC_HDR_PLUS|DYNAMIC_HDR_VIVID|DOVI_RPU_BUFFER|DOVI_METADATA)$/ { print $1 }' \
            | sort -u)
        for t in "${names[@]}"; do TM_STRIP+=",sidedata=mode=delete:type=$t"; done
    fi
    # Newer ffmpeg can write a Dolby Vision RPU from libx265; never for SDR output
    if LC_ALL=C "${FFMPEG[@]}" -hide_banner -h "encoder=$(enc_name)" 2>/dev/null | awk '$1 == "-dolbyvision" { f = 1 } END { exit !f }'; then
        ENC_HDR_ARGS=(-dolbyvision:v 0)
    fi
    return 0
}

# Picks a value off a whitelist of names zscale understands, else a default
pick_name() {
    local v=$1 def=$2 ok
    shift 2
    for ok in "$@"; do [ "$v" = "$ok" ] && { printf '%s' "$v"; return 0; }; done
    printf '%s' "$def"
}

# Decides what happens to an HDR / BT.2020 file. Sets HDR_CONVERT=1, or
# HDR_SKIP_WHY with the reason it can't be converted.
hdr_decide() {
    HDR_CONVERT=0; HDR_SKIP_WHY=""
    [ -n "$PR_KIND" ] || return 0
    if [ "$HDR" = skip ]; then
        HDR_SKIP_WHY="--hdr is set to skip"
    elif [ "$PR_KIND" = unsure ]; then
        HDR_SKIP_WHY="BT.2020 with no transfer tag, could be HDR or SDR, check it by hand"
    elif [ -z "$TM_BACKEND" ]; then
        HDR_SKIP_WHY="no working tone mapping filter ($TM_REASON)"
    elif [ "$PR_KIND" = dv-rpu ] && [ "$TM_BACKEND" != libplacebo ]; then
        HDR_SKIP_WHY="needs the libplacebo backend, zscale would get the colours wrong"
    else
        HDR_CONVERT=1
    fi
    return 0
}

# Builds TM_VF: scaling + conversion to SDR BT.709, ending in software
# frames of format $SW_FMT. $1 = output height (number, quoted expression,
# or empty for no scaling).
build_tonemap_vf() {
    local h=$1 planar=yuv420p vf="" opts tin min pin rin
    [ "$BIT_DEPTH" -eq 10 ] && planar=yuv420p10le

    if [ "$TM_BACKEND" = libplacebo ]; then
        # libplacebo reads the colour tags, HDR10/HDR10+ metadata and the
        # Dolby Vision RPU from the frames itself, and scales on the GPU too
        opts=""
        [ -n "$h" ] && opts="w=-2:h=$h:"
        opts+="colorspace=bt709:color_primaries=bt709:color_trc=bt709:range=tv:format=$planar"
        [ "$TM_CURVE" != auto ] && opts+=":tonemapping=$TM_CURVE"
        vf="libplacebo=$opts"
    else
        # zscale needs the input described exactly, or it refuses to convert.
        # Scaling first keeps the float RGB stage at the small output size.
        tin=$(pick_name "$PR_TRC" bt709 smpte2084 arib-std-b67 bt709 bt2020-10 bt2020-12 smpte170m bt470bg bt470m smpte240m iec61966-2-1)
        min=$(pick_name "$PR_SPACE" bt2020nc bt2020nc bt2020c bt709 bt470bg smpte170m smpte240m fcc ycgco)
        pin=$(pick_name "$PR_PRIM" bt2020 bt2020 bt709 bt470m bt470bg smpte170m smpte240m film smpte431 smpte432)
        rin=$(pick_name "$PR_RANGE" tv tv pc)
        [ -n "$h" ] && vf="scale=w=-2:h=$h,"
        vf+="zscale=tin=$tin:min=$min:pin=$pin:rin=$rin:"
        if [ "$PR_KIND" = gamut ]; then
            # SDR already: only the primaries and matrix change
            vf+="t=bt709:m=bt709:p=bt709:r=tv:d=error_diffusion,format=$planar"
        else
            vf+="t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=$TM_CURVE:desat=0,"
            vf+="zscale=t=bt709:m=bt709:r=tv:d=error_diffusion,format=$planar"
        fi
    fi
    [ "$planar" != "$SW_FMT" ] && vf+=",format=$SW_FMT"
    TM_VF="$vf$TM_STRIP"
}

tonemap_desc() {
    case $PR_KIND in
        gamut) printf 'gamut mapped to BT.709 with %s' "$TM_BACKEND" ;;
        *)     printf 'tone mapped to SDR BT.709 with %s, curve %s' "$TM_BACKEND" "$TM_CURVE" ;;
    esac
}

# Sets PRE_INPUT (options before -i) and VF for one attempt.
# $1 = cpu | gpu | sw     $2 = output height, or empty for no scaling
# With HDR_CONVERT set, the frames go through TM_VF in system memory: the
# GPU attempt decodes on the GPU and lets ffmpeg download the frames, since
# the GPU scalers can't tone map (libplacebo still runs on the GPU).
PRE_INPUT=(); VF=""
# libplacebo with a Vulkan device from ffmpeg. For vaapi the Vulkan device is
# derived from the VAAPI one, so hwupload can hand frames back to the encoder.
video_pipeline_lp_device() {
    local vk=(-init_hw_device vulkan=vk -filter_hw_device vk)
    local va=(-init_hw_device "vaapi=va:$VAAPI_DEVICE" -init_hw_device vulkan=vk@va -filter_hw_device vk)
    VF=$TM_VF
    case $1:$ENCODER in
        cpu:*)        PRE_INPUT=("${vk[@]}") ;;
        gpu:nvidia)   PRE_INPUT=(-hwaccel cuda "${vk[@]}") ;;
        sw:nvidia)    PRE_INPUT=("${vk[@]}") ;;
        gpu:vaapi)    PRE_INPUT=("${va[@]}" -hwaccel vaapi -hwaccel_device va); VF="$TM_VF,hwupload=derive_device=vaapi" ;;
        sw:vaapi)     PRE_INPUT=("${va[@]}"); VF="$TM_VF,hwupload=derive_device=vaapi" ;;
    esac
}

video_pipeline() {
    local mode=$1 h=$2 sc=""
    PRE_INPUT=()
    if [ "$HDR_CONVERT" -ne 0 ]; then
        build_tonemap_vf "$h"
        if [ "$TM_BACKEND" = libplacebo ] && [ "$LP_DEVICE" -ne 0 ]; then
            video_pipeline_lp_device "$mode"
            return 0
        fi
        case $mode in
            cpu) VF=$TM_VF ;;
            gpu)
                if [ "$ENCODER" = nvidia ]; then
                    PRE_INPUT=(-hwaccel cuda)
                    VF=$TM_VF
                else
                    PRE_INPUT=(-init_hw_device "vaapi=va:$VAAPI_DEVICE" -hwaccel vaapi -hwaccel_device va -filter_hw_device va)
                    VF="$TM_VF,hwupload"
                fi ;;
            sw)
                if [ "$ENCODER" = nvidia ]; then
                    VF=$TM_VF
                else
                    PRE_INPUT=(-vaapi_device "$VAAPI_DEVICE")
                    VF="$TM_VF,hwupload"
                fi ;;
        esac
        return 0
    fi
    case $mode in
        cpu)
            [ -n "$h" ] && sc="scale=w=-2:h=$h,"
            VF="${sc}format=$SW_FMT" ;;
        gpu)
            [ -n "$h" ] && sc="w=-2:h=$h:"
            if [ "$ENCODER" = nvidia ]; then
                PRE_INPUT=(-hwaccel cuda -hwaccel_output_format cuda)
                VF="scale_cuda=${sc}format=$HW_FMT"
            else
                PRE_INPUT=(-hwaccel vaapi -hwaccel_device "$VAAPI_DEVICE" -hwaccel_output_format vaapi)
                VF="scale_vaapi=${sc}format=$HW_FMT"
            fi ;;
        sw)
            [ -n "$h" ] && sc="scale=w=-2:h=$h,"
            if [ "$ENCODER" = nvidia ]; then
                VF="${sc}format=$SW_FMT"
            else
                PRE_INPUT=(-vaapi_device "$VAAPI_DEVICE")
                VF="${sc}format=$SW_FMT,hwupload"
            fi ;;
    esac
}

# The most telling error line of the latest attempt in an ffmpeg log: the
# first specific one, skipping ffmpeg's generic closing lines
attempt_error() {
    awk '
        /^### attempt/ { first = ""; last = ""; next }
        /^###/ { next }
        { sub(/^\[[^]]* @ [^]]*\] */, "") }
        /Conversion failed|Nothing was written|Error while filtering|Error while processing|Terminating thread/ { next }
        /[Ee]rror|[Ff]ailed|[Ii]nvalid|[Ii]mpossible|not supported|No such/ { if (first == "") first = $0; last = $0 }
        END { print (first != "" ? first : last) }' "$1" 2>/dev/null
}

attempt_label() {
    case $1 in
        cpu) printf '%s\n' "libx265 on CPU" ;;
        gpu) printf '%s\n' "$(enc_name), GPU decode" ;;
        sw)  printf '%s\n' "$(enc_name), CPU decode" ;;
    esac
}

# ===========================================================================
# Probing
# ===========================================================================
# Fills P (flat ffprobe output) and the PR_* summary variables.
probe_file() {
    local f=$1 out line key val i k s
    P=()
    PR_SI=""; PR_VIDX=""; PR_VCODEC=""; PR_W=""; PR_H=""; PR_PIXFMT=""
    PR_TRC=""; PR_PRIM=""; PR_SPACE=""; PR_RANGE=""; PR_HDR=""; PR_MARKER=""; PR_DUR_US=0
    PR_KIND=""; PR_FPS=""
    out=$("${FFPROBE[@]}" -v error -analyzeduration 100M -probesize 100M \
          -show_streams -show_format -of flat -i "$f" 2>/dev/null) || return 1
    [ -n "$out" ] || return 1
    while IFS= read -r line; do
        key=${line%%=*}; val=${line#*=}
        if [[ ${#val} -ge 2 && $val == \"*\" ]]; then val=${val:1:${#val}-2}; val=${val//\\\"/\"}; fi
        P[$key]=$val
    done <<< "$out"

    # Main video = first video stream that is not cover art / a thumbnail
    for (( i = 0; ; i++ )); do
        [ -n "${P[streams.stream.$i.index]:-}" ] || break
        if [ "${P[streams.stream.$i.codec_type]:-}" = video ] && [ "${P[streams.stream.$i.disposition.attached_pic]:-0}" != 1 ]; then
            PR_SI=$i; break
        fi
    done

    for k in "${!P[@]}"; do
        if [ "${k,,}" = "format.tags.${MARKER_TAG,,}" ]; then PR_MARKER=${P[$k]}; fi
    done

    PR_DUR_US=$(secs_to_us "${P[format.duration]:-}")
    [ -n "$PR_SI" ] || return 0

    s="streams.stream.$PR_SI"
    PR_VIDX=${P[$s.index]}
    PR_VCODEC=${P[$s.codec_name]:-unknown}
    PR_W=${P[$s.width]:-}
    PR_H=${P[$s.height]:-}
    PR_PIXFMT=${P[$s.pix_fmt]:-}
    PR_FPS=${P[$s.avg_frame_rate]:-}
    PR_TRC=${P[$s.color_transfer]:-}
    PR_PRIM=${P[$s.color_primaries]:-}
    PR_SPACE=${P[$s.color_space]:-}
    PR_RANGE=${P[$s.color_range]:-}
    [ "$PR_DUR_US" -gt 0 ] || PR_DUR_US=$(secs_to_us "${P[$s.duration]:-}")

    # HDR / Dolby Vision detection. DV profile 5 often has no PQ transfer tag,
    # so the DOVI configuration record and dvh1/dvhe tags are checked too.
    # A DV stream whose base layer is HDR10 or HLG (profiles 7, 8.1, 8.4) can
    # be tone mapped from that base layer by any backend. Profile 5 has no
    # such base layer (compatibility id 0): only the RPU gives correct
    # colours, and only libplacebo applies it.
    local dv=0 compat="" hdr10p=0
    for k in "${!P[@]}"; do
        case $k in
            streams.stream.*.side_data_type)
                [[ ${P[$k]} == *DOVI* || ${P[$k]} == *"Dolby Vision"* ]] && dv=1
                [[ ${P[$k]} == *"HDR10+"* || ${P[$k]} == *"SMPTE2094-40"* ]] && hdr10p=1 ;;
            streams.stream.*.codec_tag_string) [[ ${P[$k]} =~ ^(dvh1|dvhe|dva1|dvav)$ ]] && dv=1 ;;
            "$s".side_data_list.*.dv_bl_signal_compatibility_id) compat=${P[$k]} ;;
        esac
    done
    local base_ok=0
    case $PR_TRC in smpte2084|arib-std-b67) base_ok=1 ;; esac
    if [ "$dv" -ne 0 ]; then
        if [ "$base_ok" -eq 0 ] || [ "$compat" = 0 ]; then
            PR_HDR="Dolby Vision, no HDR10/HLG base layer (e.g. profile 5)"; PR_KIND="dv-rpu"
        elif [ "$PR_TRC" = arib-std-b67 ]; then
            PR_HDR="Dolby Vision with HLG base layer"; PR_KIND=hlg
        else
            PR_HDR="Dolby Vision with HDR10 base layer"; PR_KIND=pq
        fi
    elif [ "$PR_TRC" = smpte2084 ]; then
        if [ "$hdr10p" -ne 0 ]; then PR_HDR="HDR10+ / PQ (smpte2084)"; else PR_HDR="HDR10 / PQ (smpte2084)"; fi
        PR_KIND=pq
    elif [ "$PR_TRC" = arib-std-b67 ]; then
        PR_HDR="HLG (arib-std-b67)"; PR_KIND=hlg
    elif [ "$PR_PRIM" = bt2020 ]; then
        if known "$PR_TRC"; then
            PR_HDR="BT.2020 SDR, transfer $PR_TRC"; PR_KIND=gamut
        else
            PR_HDR="BT.2020 colour with no transfer tag"; PR_KIND=unsure
        fi
    fi
    return 0
}

join_parts() {
    local out="" p
    for p in "$@"; do out+="${out:+, }$p"; done
    printf '%s' "${out:-none}"
}

# "fre,ger,fre" becomes "fre,ger"
uniq_join() {
    local x joined="" seen_csv=","
    for x in "$@"; do
        case $seen_csv in *",$x,"*) continue ;; esac
        seen_csv+="$x,"; joined+="${joined:+,}$x"
    done
    printf '%s' "$joined"
}

is_lossless_audio() {
    case $1 in
        truehd|mlp|flac|alac|ape|wavpack|tta|pcm_*) return 0 ;;
        dts) [[ $2 == *"HD MA"* ]] && return 0 ;;
    esac
    return 1
}

# One code per language, so "en", "eng" and "english" match each other.
# Covers the usual two-letter, bibliographic and terminology codes.
lang_canon() {
    local l=${1,,}
    l=${l%%-*}; l=${l%%_*}
    case $l in
        en|eng|english)        l=eng ;;
        ja|jpn|japanese)       l=jpn ;;
        de|ger|deu|german)     l=ger ;;
        fr|fre|fra|french)     l=fre ;;
        es|spa|spanish)        l=spa ;;
        it|ita|italian)        l=ita ;;
        zh|chi|zho|chinese)    l=chi ;;
        ko|kor|korean)         l=kor ;;
        ru|rus|russian)        l=rus ;;
        pt|por|portuguese)     l=por ;;
        nl|dut|nld|dutch)      l=dut ;;
        sv|swe|swedish)        l=swe ;;
        no|nor|nob|nno|norwegian) l=nor ;;
        da|dan|danish)         l=dan ;;
        fi|fin|finnish)        l=fin ;;
        pl|pol|polish)         l=pol ;;
        cs|cze|ces|czech)      l=cze ;;
        hu|hun|hungarian)      l=hun ;;
        el|gre|ell|greek)      l=gre ;;
        tr|tur|turkish)        l=tur ;;
        ar|ara|arabic)         l=ara ;;
        he|heb|hebrew)         l=heb ;;
        hi|hin|hindi)          l=hin ;;
        th|tha|thai)           l=tha ;;
        uk|ukr|ukrainian)      l=ukr ;;
        ro|rum|ron|romanian)   l=rum ;;
    esac
    printf '%s' "$l"
}

# 0 when a track's language tag is on the list. Untagged tracks are not.
lang_listed() {
    local lang w langs=()
    lang=$(lang_canon "$1")
    [ -n "$lang" ] || return 1
    IFS=, read -r -a langs <<< "$2" || true
    for w in "${langs[@]}"; do
        [ "$(lang_canon "$w")" = "$lang" ] && return 0
    done
    return 1
}

# 0 when a track should be kept: no list, no language tag, a tag that says
# "unknown", or a language on the list
lang_wanted() {
    local lang w langs=()
    [ -n "$2" ] || return 0
    lang=$(lang_canon "$1")
    case $lang in ""|und|unk|unknown|mul|mis|zxx) return 0 ;; esac
    IFS=, read -r -a langs <<< "$2" || true
    for w in "${langs[@]}"; do
        [ "$(lang_canon "$w")" = "$lang" ] && return 0
    done
    return 1
}

# Builds MAP_ARGS for all non-video streams and plan summaries. The video
# map comes from the encode loop, since a converted file maps a filter
# output instead of the input stream. Output stream 0 is always the video.
# LEFT_OUT counts the audio and subtitle tracks the language lists leave out.
MAP_ARGS=(); PLAN_AUDIO=""; PLAN_SUBS=""; LEFT_OUT=0
build_stream_args() {
    local i=0 oi=1 idx type codec ch br a_copy=0 a_enc=0 s_copy=0 s_conv=0 att=0
    local enc_from=() dropped=() lang a_left=() s_left=() a_list=$AUDIO_LANGUAGES a_all=0 a_kept=0 flag
    local a_main="" a_first="" a_main_kept="" a_want=0 a_alt="" a_alt_listed="" a_alt_first="" a_moved=""
    # ffmpeg carries each track's flags over by itself. But when no kept track
    # of a type is marked default, it marks the first one, which turns on
    # subtitles that were off. Setting any flag by hand stops that, and the
    # video is the one track where "default" is always right.
    MAP_ARGS=(-disposition:0 default)
    # a_main is the audio track a player starts with: the first one marked
    # default, or the first one when none is. The a_alt ones are who takes over
    # if that track gets left out: the first kept track that's marked default,
    # then the first in a listed language, then the first kept.
    while [ -n "${P[streams.stream.$i.index]:-}" ]; do
        if [ "${P[streams.stream.$i.codec_type]:-}" = audio ]; then
            lang=${P[streams.stream.$i.tags.language]:-}
            flag=${P[streams.stream.$i.disposition.default]:-0}
            a_all=$(( a_all + 1 ))
            [ -n "$a_first" ] || a_first=$i
            if [ -z "$a_main" ] && [ "$flag" = 1 ]; then a_main=$i; fi
            if lang_listed "$lang" "$a_list"; then
                a_kept=$(( a_kept + 1 ))
                [ -n "$a_alt_listed" ] || a_alt_listed=$i
            fi
            if lang_wanted "$lang" "$a_list"; then
                a_want=$(( a_want + 1 ))
                [ -n "$a_alt_first" ] || a_alt_first=$i
                if [ -z "$a_alt" ] && [ "$flag" = 1 ]; then a_alt=$i; fi
            fi
        fi
        i=$(( i + 1 ))
    done
    i=0
    a_main=${a_main:-$a_first}
    if [ -n "$a_list" ] && [ "$a_all" -gt 0 ]; then
        # When no audio track is in a listed language, keep all the audio rather
        # than leave the file with only whatever happened to be untagged. With
        # KEEP_DEFAULT_AUDIO=no the untagged ones are enough, and this only
        # steps in when the file would end up silent.
        if [ "$a_want" -eq 0 ] || { [ "$KEEP_DEFAULT_AUDIO" = yes ] && [ "$a_kept" -eq 0 ]; }; then
            a_list=""; a_left=("none in $AUDIO_LANGUAGES, so all kept")
        elif [ "$KEEP_DEFAULT_AUDIO" = no ]; then
            lang=${P[streams.stream.$a_main.tags.language]:-}
            if ! lang_wanted "$lang" "$a_list"; then
                a_main=${a_alt:-${a_alt_listed:-$a_alt_first}}
                a_moved="default is now ${P[streams.stream.$a_main.tags.language]:-untagged} (was $lang)"
            fi
        fi
    fi
    while [ -n "${P[streams.stream.$i.index]:-}" ]; do
        idx=${P[streams.stream.$i.index]}
        type=${P[streams.stream.$i.codec_type]:-}
        codec=${P[streams.stream.$i.codec_name]:-unknown}
        lang=${P[streams.stream.$i.tags.language]:-}
        if [ "$type" = audio ] && ! lang_wanted "$lang" "$a_list"; then
            if [ "$i" != "$a_main" ]; then a_left+=("$lang"); i=$(( i + 1 )); continue; fi
            a_main_kept=$lang
        fi
        if [ "$type" = subtitle ] && ! lang_wanted "$lang" "$SUBTITLE_LANGUAGES"; then
            s_left+=("$lang"); i=$(( i + 1 )); continue
        fi
        case $type in
            audio)
                MAP_ARGS+=(-map "0:$idx")
                # + adds to the flags it has, like "original" or "dub"
                [ "$i" != "$a_main" ] || MAP_ARGS+=("-disposition:$oi" +default)
                if [ "$LOSSLESS_AUDIO" != keep ] && is_lossless_audio "$codec" "${P[streams.stream.$i.profile]:-}"; then
                    ch=${P[streams.stream.$i.channels]:-2}
                    [[ $ch =~ ^[0-9]+$ ]] || ch=2
                    case $LOSSLESS_AUDIO in
                        eac3)
                            if [ "$ch" -le 2 ]; then br=224k; else br=640k; fi
                            MAP_ARGS+=("-c:$oi" eac3 "-b:$oi" "$br")
                            [ "$ch" -gt 6 ] && MAP_ARGS+=("-ac:$oi" 6) ;;
                        aac)
                            if [ "$ch" -le 2 ]; then br=192k; elif [ "$ch" -le 6 ]; then br=384k; else br=512k; fi
                            MAP_ARGS+=("-c:$oi" aac "-b:$oi" "$br") ;;
                        opus)
                            if [ "$ch" -le 2 ]; then br=128k; elif [ "$ch" -le 6 ]; then br=256k; else br=384k; fi
                            # libopus rejects layouts like 5.1(side) unless remapped
                            MAP_ARGS+=("-c:$oi" libopus "-b:$oi" "$br" "-filter:$oi" "aformat=channel_layouts=7.1|6.1|5.1|5.0|quad|stereo|mono") ;;
                    esac
                    a_enc=$(( a_enc + 1 )); enc_from+=("$codec ${ch}ch")
                else
                    MAP_ARGS+=("-c:$oi" copy); a_copy=$(( a_copy + 1 ))
                fi
                oi=$(( oi + 1 )) ;;
            subtitle)
                case $codec in
                    subrip|srt|ass|ssa|webvtt|hdmv_pgs_subtitle|dvd_subtitle|dvb_subtitle)
                        MAP_ARGS+=(-map "0:$idx" "-c:$oi" copy); oi=$(( oi + 1 )); s_copy=$(( s_copy + 1 )) ;;
                    mov_text|text|sami|microdvd|subviewer|subviewer1|jacosub|realtext|stl|pjs|mpl2|vplayer)
                        MAP_ARGS+=(-map "0:$idx" "-c:$oi" srt); oi=$(( oi + 1 )); s_conv=$(( s_conv + 1 )) ;;
                    *)
                        dropped+=("$codec") ;;
                esac ;;
            attachment)
                MAP_ARGS+=(-map "0:$idx" "-c:$oi" copy); oi=$(( oi + 1 )); att=$(( att + 1 )) ;;
        esac
        i=$(( i + 1 ))
    done

    # Subtitles dropped because MKV can't hold them don't count, and neither
    # does a_left when it only says that all audio was kept
    LEFT_OUT=${#s_left[@]}
    [ -z "$a_list" ] || LEFT_OUT=$(( LEFT_OUT + ${#a_left[@]} ))

    local parts=()
    [ "$a_copy" -ne 0 ] && parts+=("$a_copy copied")
    [ "$a_enc" -ne 0 ]  && parts+=("$a_enc re-encoded to ${LOSSLESS_AUDIO^^} ($(IFS=,; printf '%s' "${enc_from[*]}"))")
    if [ -z "$a_list" ] && [ "${#a_left[@]}" -ne 0 ]; then
        parts+=("${a_left[0]}")
    elif [ "${#a_left[@]}" -ne 0 ]; then
        parts+=("${#a_left[@]} left out ($(uniq_join "${a_left[@]}"))")
    fi
    [ -z "$a_main_kept" ] || parts+=("default track kept ($a_main_kept)")
    [ -z "$a_moved" ] || parts+=("$a_moved")
    PLAN_AUDIO=$(join_parts "${parts[@]}")
    parts=()
    [ "$s_copy" -ne 0 ] && parts+=("$s_copy copied")
    [ "$s_conv" -ne 0 ] && parts+=("$s_conv converted to SRT")
    [ "${#s_left[@]}" -ne 0 ] && parts+=("${#s_left[@]} left out ($(uniq_join "${s_left[@]}"))")
    [ "${#dropped[@]}" -ne 0 ] && parts+=("${#dropped[@]} dropped ($(IFS=,; printf '%s' "${dropped[*]}"): not supported in MKV)")
    [ "$att" -ne 0 ]    && parts+=("$att attachment(s)/fonts kept")
    PLAN_SUBS=$(join_parts "${parts[@]}")
    return 0
}

# Colour tags for the output. Carried over when known; an untagged HD source
# is tagged BT.709, because once downscaled to SD most players would assume
# BT.601 and shift the colours.
COLOR_ARGS=()
known() { [ -n "$1" ] && [ "$1" != unknown ] && [ "$1" != reserved ]; }
build_color_args() {
    COLOR_ARGS=()
    if [ "$HDR_CONVERT" -ne 0 ]; then
        COLOR_ARGS=(-color_primaries bt709 -color_trc bt709 -colorspace bt709 -color_range tv)
        return 0
    fi
    if known "$PR_PRIM" || known "$PR_TRC" || known "$PR_SPACE"; then
        known "$PR_PRIM"  && COLOR_ARGS+=(-color_primaries "$PR_PRIM")
        known "$PR_TRC"   && COLOR_ARGS+=(-color_trc "$PR_TRC")
        known "$PR_SPACE" && COLOR_ARGS+=(-colorspace "$PR_SPACE")
    elif [[ $PR_H =~ ^[0-9]+$ && $PR_W =~ ^[0-9]+$ ]] && { [ "$PR_H" -ge 720 ] || [ "$PR_W" -ge 1280 ]; }; then
        COLOR_ARGS+=(-color_primaries bt709 -color_trc bt709 -colorspace bt709)
    fi
    known "$PR_RANGE" && COLOR_ARGS+=(-color_range "$PR_RANGE")
    return 0
}

# The colour space and range from COLOR_ARGS as a setparams filter, put at
# the end of the chain. ffmpeg 7.1 and newer treat -colorspace and
# -color_range as something the filter chain must deliver, and when the
# frames are still on the GPU (scale_vaapi, scale_cuda, hwupload) it inserts
# a converter that can't run there: "Impossible to convert between the
# formats supported by the filter ...". setparams declares the values
# without converting anything, which is all those flags ever meant here.
color_tag_vf() {
    local i opts=""
    for (( i = 0; i < ${#COLOR_ARGS[@]} - 1; i++ )); do
        case ${COLOR_ARGS[i]} in
            -colorspace)  opts+="${opts:+:}colorspace=${COLOR_ARGS[i+1]}" ;;
            -color_range) opts+="${opts:+:}range=${COLOR_ARGS[i+1]}" ;;
        esac
    done
    [ -z "$opts" ] || printf ',setparams=%s' "$opts"
}

# ===========================================================================
# Progress display (reads ffmpeg -progress output on stdin)
# ===========================================================================
# Runs one ffmpeg command in the background with the progress meter reading
# a FIFO, and waits for it. In the background, a signal reaches our traps at
# once; in the foreground bash would hold it until ffmpeg finished the whole
# file. Arguments: ffmpeg log, give-up size in bytes, then the command.
# Sets ENC_RC to ffmpeg's exit status.
ENC_PID=""; ENC_RC=0; EARLY_STOP=0; ENC_DIR=""
run_encode() {
    local log=$1 limit=$2 fifo pm_pid
    shift 2
    ENC_DIR=$(mktemp -d "${TMPDIR:-/tmp}/media_transcode.XXXXXX") || die "Could not make a temp dir."
    fifo="$ENC_DIR/progress"
    mkfifo -- "$fifo" || die "Could not make a FIFO in $ENC_DIR."
    progress_meter "$PR_DUR_US" "$limit" "$PR_FPS" < "$fifo" &
    pm_pid=$!
    "$@" 2>>"$log" > "$fifo" &
    ENC_PID=$!
    # wait returns early (over 128) whenever a trap runs; keep waiting until
    # ffmpeg itself has exited
    ENC_RC=0
    wait "$ENC_PID" || ENC_RC=$?
    while [ "$ENC_RC" -gt 128 ] && kill -0 "$ENC_PID" 2>/dev/null; do
        ENC_RC=0
        wait "$ENC_PID" || ENC_RC=$?
    done
    ENC_PID=""
    wait "$pm_pid" 2>/dev/null || true
    rm -rf -- "$ENC_DIR"; ENC_DIR=""
}

# Ask a running encode to stop, the way Ctrl+C does: ffmpeg closes the file
# and exits, and podman passes the signal on to it. Waits up to 30 seconds.
stop_encoder() {
    local n=0
    if [ -z "$ENC_PID" ]; then
        [ -z "$ENC_DIR" ] || rm -rf -- "$ENC_DIR"
        ENC_DIR=""
        return 0
    fi
    kill -TERM "$ENC_PID" 2>/dev/null || true
    while kill -0 "$ENC_PID" 2>/dev/null && [ "$n" -lt 30 ]; do sleep 1; n=$(( n + 1 )); done
    if kill -0 "$ENC_PID" 2>/dev/null; then kill -KILL "$ENC_PID" 2>/dev/null || true; fi
    wait "$ENC_PID" 2>/dev/null || true
    ENC_PID=""
    [ -z "$ENC_DIR" ] || rm -rf -- "$ENC_DIR"
    ENC_DIR=""
}

# The progress meter's signal that the file won't shrink enough
# shellcheck disable=SC2317,SC2329  # invoked via trap
on_usr2() {
    EARLY_STOP=1
    [ -z "$ENC_PID" ] || kill -TERM "$ENC_PID" 2>/dev/null || true
}

# Arguments: duration in microseconds, the give-up size in bytes (0 = none),
# and the video's frame rate, like 24000/1001. At 10% and 25% of the way
# through it projects the final size, and if that reaches the give-up size it
# tells the script with SIGUSR2.
#
# ffmpeg 7 and 8 report the time of the track that's furthest behind. With a
# subtitle track that only has a few lines, that's the time of its last line,
# and the projection comes out several times too big. So once 250 frames go by
# without the time moving, the position comes from the frame count instead.
# In ffmpeg 6 and 9 the time keeps moving, so they never get there.
progress_meter() {
    local dur_us=${1:-0} limit=${2:-0} key val out_us=0 speed="" size=0 sp=0 pm=0 bucket=-1
    local tty=0 eta est line checked=0 cp
    local frames=0 fps_n=0 fps_d=1 last_us=0 moved_at=0 stuck=0 pos_us=0 by_frames=0 t0=$SECONDS t stop_at=$limit
    [ -t 1 ] && tty=1
    if [[ ${3:-} =~ ^([0-9]+)/([0-9]+)$ ]]; then
        fps_n=$(( 10#${BASH_REMATCH[1]} )); fps_d=$(( 10#${BASH_REMATCH[2]} ))
        [ "$fps_d" -gt 0 ] || fps_n=0
    fi
    while IFS='=' read -r key val; do
        case $key in
            out_time_us) [[ $val =~ ^[0-9]+$ ]] && out_us=$val ;;
            total_size)  [[ $val =~ ^[0-9]+$ ]] && size=$val ;;
            frame)       [[ $val =~ ^[0-9]+$ ]] && frames=$val ;;
            speed)       speed=${val//[[:space:]x]/} ;;
            progress)
                sp=0
                if [[ $speed =~ ^([0-9]+)(\.([0-9]+))?$ ]]; then
                    local fr="${BASH_REMATCH[3]}00"
                    sp=$(( 10#${BASH_REMATCH[1]} * 100 + 10#${fr:0:2} ))
                fi
                pos_us=$out_us
                if [ "$out_us" -ne "$last_us" ]; then
                    last_us=$out_us; moved_at=$frames
                elif [ "$stuck" -eq 0 ] && [ "$(( frames - moved_at ))" -ge 250 ]; then
                    stuck=1
                    # Film can be flagged as 30 fps, which makes the projection
                    # a quarter too big. Without a frame rate there's none at
                    # all, and only the size cap on ffmpeg is left.
                    if [ "$fps_n" -gt 0 ]; then stop_at=$(( limit * 5 / 4 )); else limit=0; fi
                fi
                if [ "$stuck" -ne 0 ] && [ "$fps_n" -gt 0 ]; then
                    by_frames=$(( frames * 1000000 * fps_d / fps_n ))
                    [ "$by_frames" -le "$pos_us" ] || pos_us=$by_frames
                    # ffmpeg works its speed out from the same time
                    t=$(( SECONDS - t0 )); sp=0
                    [ "$t" -eq 0 ] || sp=$(( pos_us / (t * 10000) ))
                fi
                line="  $(fmt_hms $(( pos_us / 1000000 )))"
                if [ "$dur_us" -gt 0 ]; then
                    pm=$(( pos_us * 1000 / dur_us )); [ "$pm" -gt 1000 ] && pm=1000
                    line=$(printf '  %3d.%d%%  %s / %s' $(( pm / 10 )) $(( pm % 10 )) \
                           "$(fmt_hms $(( pos_us / 1000000 )))" "$(fmt_hms $(( dur_us / 1000000 )))")
                fi
                [ "$sp" -gt 0 ] && line+=$(printf '  %d.%02dx' $(( sp / 100 )) $(( sp % 100 )))
                if [ "$sp" -gt 0 ] && [ "$dur_us" -gt "$pos_us" ]; then
                    eta=$(( (dur_us - pos_us) / (sp * 10000) ))
                    line+="  ETA $(fmt_hms "$eta")"
                fi
                # Encoder lookahead and muxer buffering make early numbers meaningless
                if [ "$pm" -ge 50 ] && [ "$pos_us" -ge 120000000 ] && [ "$size" -gt 0 ]; then
                    est=$(( size * 1000 / pm ))
                    line+="  ~$(fmt_size "$est") final"
                fi
                # Check once at 10% and once at 25%, with at least a minute in
                for cp in 100 250; do
                    if [ "$limit" -gt 0 ] && [ "$checked" -lt "$cp" ] && [ "$pm" -ge "$cp" ] \
                       && [ "$pos_us" -ge 60000000 ] && [ "$size" -gt 0 ]; then
                        checked=$cp
                        est=$(( size * 1000 / pm ))
                        if [ "$est" -ge "$stop_at" ]; then
                            [ "$tty" -ne 0 ] && printf '\r\e[K%s\n' "$line"
                            printf '  At %d%% it is on track for about %s, past the give-up size of %s. Stopping.\n' \
                                $(( cp / 10 )) "$(fmt_size "$est")" "$(fmt_size "$limit")"
                            kill -USR2 "$$" 2>/dev/null || true
                            tty=0; limit=0; dur_us=0
                        fi
                    fi
                done
                if [ "$tty" -ne 0 ]; then
                    printf '\r\e[K%s' "$line"
                elif [ "$dur_us" -gt 0 ] && [ "$(( pm / 100 ))" -gt "$bucket" ]; then
                    bucket=$(( pm / 100 )); printf '%s\n' "$line"
                fi
                [ "$val" = end ] && break ;;
        esac
    done
    [ "$tty" -ne 0 ] && printf '\n'
    cat > /dev/null   # drain anything left so ffmpeg never blocks on the pipe
}

# ===========================================================================
# File handling
# ===========================================================================
# Lock files are deleted on release. A process that opened the file just
# before it was deleted would then lock a dead inode, so after locking we
# check that the path still points at the inode we hold, and retry if not.
acquire_lock() {
    [ "$HAVE_FLOCK" -ne 0 ] || return 0
    local f="$LOCK_DIR/$1.lock" _
    for _ in 1 2 3; do
        if ! exec {LOCK_FD}>>"$f"; then LOCK_FD=""; return 2; fi
        if ! flock -n "$LOCK_FD"; then
            exec {LOCK_FD}>&-; LOCK_FD=""; return 1
        fi
        # bash's -ef compares device and inode, and for /dev/fd/N it looks
        # at the open descriptor itself
        if [ "/dev/fd/$LOCK_FD" -ef "$f" ]; then
            LOCK_FILE=$f; return 0
        fi
        exec {LOCK_FD}>&-; LOCK_FD=""
    done
    return 1
}

release_lock() {
    if [ -n "$LOCK_FD" ]; then
        rm -f -- "$LOCK_FILE"
        exec {LOCK_FD}>&-
        LOCK_FD=""; LOCK_FILE=""
    fi
    return 0
}

# Put an original from the in-progress dir back where it came from.
return_claim() {
    [ -n "$CLAIM_WIP" ] || return 0
    if [ ! -e "$CLAIM_WIP" ]; then :
    elif [ -e "$CLAIM_SRC" ]; then
        warn "Could not put back $CLAIM_WIP: $CLAIM_SRC exists. Left in the in-progress dir."
    elif safe_move "$CLAIM_WIP" "$CLAIM_SRC"; then
        info "  Put the original back from the in-progress dir."
    else
        warn "Could not put back $CLAIM_WIP to $CLAIM_SRC."
    fi
    CLAIM_WIP=""; CLAIM_SRC=""
}

# Move without ever overwriting. Succeeds only if the source is gone afterwards.
# mv -n is not POSIX, but GNU, BSD and BusyBox mv all have it.
safe_move() {
    local from=$1 to=$2 rc=0
    [ -e "$to" ] && return 1
    MOVE_FROM=$from; MOVE_TO=$to
    mv -n -- "$from" "$to" 2>/dev/null || rc=1
    MOVE_FROM=""; MOVE_TO=""
    [ "$rc" -eq 0 ] && [ ! -e "$from" ] && [ -e "$to" ]
}

# A move cut short by Ctrl+C or an error. While the source still exists the
# destination can only be a partial copy, so it goes. Never the only copy.
undo_partial_move() {
    if [ -n "$MOVE_TO" ] && [ -e "$MOVE_FROM" ] && [ -e "$MOVE_TO" ]; then
        rm -f -- "$MOVE_TO" && info "Removed partial copy: $MOVE_TO"
    fi
    MOVE_FROM=""; MOVE_TO=""
    return 0
}

# Adds a timestamp before the extension when the path is taken. Works on the
# file name only, so a dot in a folder name can't be mistaken for one.
unique_path() {
    local p=$1 dir name base ext=""
    [ -e "$p" ] || { printf '%s' "$p"; return; }
    dir=${p%/*}; name=${p##*/}
    base=$name
    if [[ $name == ?*.* ]]; then base=${name%.*}; ext=".${name##*.}"; fi
    printf '%s/%s.%s%s' "$dir" "$base" "$(date +%Y%m%d-%H%M%S)" "$ext"
}

# Delete / archive / keep the original after a verified transcode.
handle_original() {
    local input=$1 src=$2 rel=$3 dest
    case $ORIGINALS in
        delete)
            rm -f -- "$input" || { ORIG_MSG="could not delete $input"; return 1; }
            ORIG_MSG="original deleted" ;;
        archive)
            dest=$(unique_path "$ARCHIVE_DIR/$rel")
            mkdir -p -- "${dest%/*}" || { ORIG_MSG="could not create ${dest%/*}"; return 1; }
            same_fs "$input" "${dest%/*}" || info "  Copying original to archive (different filesystem)..."
            safe_move "$input" "$dest" || { ORIG_MSG="could not move original to $dest"; return 1; }
            ORIG_MSG="original archived to $dest" ;;
        keep)
            if [ "$input" != "$src" ]; then
                safe_move "$input" "$src" || { ORIG_MSG="could not put the original back from the in-progress dir ($input)"; return 1; }
            fi
            ORIG_MSG="original kept" ;;
    esac
    CLAIM_WIP=""; CLAIM_SRC=""
    return 0
}

log_hdr() {
    if [ ! -f "$HDR_LOG" ]; then
        {
            printf '# HDR videos log, created %s\n' "$(date)"
            printf '# These HDR / Dolby Vision / BT.2020 files were skipped. The run log says why for each.\n'
            printf '# Convert them by hand (e.g. HandBrake), or fix the cause and run again.\n\n'
        } > "$HDR_LOG" 2>/dev/null || return 0
    fi
    if ! grep -qxF -- "$1" "$HDR_LOG" 2>/dev/null; then
        printf '%s\n' "$1" >> "$HDR_LOG" 2>/dev/null || true
    fi
    return 0
}

verify_output() {
    local f=$1 want=$2 out got diff tol
    out=$("${FFPROBE[@]}" -v error -show_entries format=duration:stream=codec_type -of flat -i "$f" 2>/dev/null) \
        || { VERIFY_MSG="output cannot be read by ffprobe"; return 1; }
    grep -q 'codec_type="video"' <<< "$out" || { VERIFY_MSG="output has no video stream"; return 1; }
    if [ "$want" -gt 0 ]; then
        got=$(sed -n 's/^format\.duration="\(.*\)"$/\1/p' <<< "$out")
        got=$(secs_to_us "$got")
        diff=$(( got > want ? got - want : want - got ))
        tol=$(( want / 200 )); [ "$tol" -lt 5000000 ] && tol=5000000
        if [ "$diff" -gt "$tol" ]; then
            VERIFY_MSG="duration mismatch: source $(fmt_hms $(( want / 1000000 ))), output $(fmt_hms $(( got / 1000000 )))"
            return 1
        fi
    fi
    [ "$HDR_CONVERT" -ne 0 ] && { verify_sdr "$f" || return 1; }
    return 0
}

# A converted file must come out tagged BT.709 with no HDR or Dolby Vision
# metadata left in the container or the first frame, or players would treat
# SDR pixels as HDR. Checked here so a bad output never replaces a source.
verify_sdr() {
    local f=$1 out trc
    out=$("${FFPROBE[@]}" -v error -select_streams v:0 -show_streams -of flat -i "$f" 2>/dev/null) \
        || { VERIFY_MSG="output cannot be read by ffprobe"; return 1; }
    out+=$'\n'$("${FFPROBE[@]}" -v error -select_streams v:0 -read_intervals '%+#1' -show_frames -of flat -i "$f" 2>/dev/null || true)
    trc=$(sed -n 's/^streams\.stream\.0\.color_transfer="\(.*\)"$/\1/p' <<< "$out")
    if [ "$trc" != bt709 ]; then
        VERIFY_MSG="converted output is tagged transfer '${trc:-none}', not bt709"; return 1
    fi
    if grep -qiE 'side_data_type="[^"]*(Mastering display|Content light level|DOVI|Dolby Vision|HDR Dynamic|HDR10)' <<< "$out"; then
        VERIFY_MSG="converted output still carries HDR / Dolby Vision metadata"; return 1
    fi
    return 0
}

mark() {
    local cat=$1; shift
    case $cat in
        done)   CNT_DONE=$(( CNT_DONE + 1 ));     printf '  %sDone:%s %s\n' "$C_GRN" "$C_RST" "$*" ;;
        dry)    CNT_DRY=$(( CNT_DRY + 1 ));       printf '  %s[dry run]%s %s\n' "$C_CYN" "$C_RST" "$*" ;;
        hdr)    CNT_HDR=$(( CNT_HDR + 1 ));       printf '  %sSkipped, HDR:%s %s\n' "$C_YEL" "$C_RST" "$*" ;;
        skip)   CNT_SKIP=$(( CNT_SKIP + 1 ));     printf '  %sSkipped:%s %s\n' "$C_YEL" "$C_RST" "$*" ;;
        nogain) CNT_NOGAIN=$(( CNT_NOGAIN + 1 )); printf '  %sNot worth it:%s %s\n' "$C_YEL" "$C_RST" "$*" ;;
        fail)   CNT_FAIL=$(( CNT_FAIL + 1 ));     printf '  %sFAILED:%s %s\n' "$C_RED" "$C_RST" "$*" >&2
                FAILED_FILES+=("$CUR_REL: $*") ;;
    esac
    log "$cat: $CUR_REL: $*"
}

# The no-gain list has a line per file: its size, a tab and its path. A file
# whose new version reached the size of the original gets a tab and 100% after
# that. Without it, --use-if-cleaned can still get a smaller file out of it.
# Arguments: size, path, and the give-up percentage it was held to.
add_nogain() {
    local line=$1$'\t'$2
    [ "$3" -lt 100 ] || line+=$'\t'"100%"
    printf '%s\n' "$line" >> "$NOGAIN_LIST"
}

# Prints "full" for a file with 100% in the list, "listed" for one without,
# and nothing for one that isn't in it
nogain_state() {
    [ -f "$NOGAIN_LIST" ] || return 0
    if grep -qxF -- "$1"$'\t'"$2"$'\t'"100%" "$NOGAIN_LIST"; then printf 'full'
    elif grep -qxF -- "$1"$'\t'"$2" "$NOGAIN_LIST"; then printf 'listed'; fi
    return 0
}

# ===========================================================================
# Per-file processing
# ===========================================================================
process_file() {
    local n=$1 src=$2 size=$3
    local rel=${src#"$INPUT_DIR"/}
    CUR_REL=$rel
    printf '\n%s[%d/%d]%s %s  %s%s%s\n' "$C_BLD" "$n" "$TOTAL" "$C_RST" "$rel" "$C_DIM" "$(fmt_size "$size")" "$C_RST"
    if [ "$DRY_RUN" -eq 0 ]; then
        local lock_rc=0
        acquire_lock "$(path_key "$rel")" || lock_rc=$?
        case $lock_rc in
            1) mark skip "being processed by another instance"; return ;;
            2) warn "Could not create a lock file in $LOCK_DIR; continuing without a lock." ;;
        esac
    fi
    process_one "$src" "$size" "$rel"
    CUR_PARTS=()
    release_lock
}

process_one() {
    local src=$1 size=$2 rel=$3

    [ -f "$src" ] || { mark skip "no longer exists (moved by another instance?)"; return; }
    size=$(file_size "$src" || printf '%s' "$size")

    # With --use-if-cleaned it takes a look at the tracks first
    local nogain
    nogain=$(nogain_state "$size" "$rel")
    if [ "$nogain" = full ] || { [ -n "$nogain" ] && [ "$USE_IF_CLEANED" = no ]; }; then
        mark skip "did not shrink enough on an earlier run (see $NOGAIN_LIST)"; return
    fi

    probe_file "$src" || { mark fail "ffprobe could not read the file"; return; }
    [ -n "$PR_MARKER" ] && { mark skip "already transcoded by this script ($PR_MARKER)"; return; }
    [ -n "$PR_VIDX" ]   || { mark skip "no video stream"; return; }

    hdr_decide
    if [ -n "$HDR_SKIP_WHY" ]; then
        [ "$DRY_RUN" -ne 0 ] || log_hdr "$src"
        mark hdr "$PR_HDR: $HDR_SKIP_WHY"; return
    fi
    if [[ -n $SKIP_CODECS && ",$SKIP_CODECS," == *",$PR_VCODEC,"* ]]; then
        mark skip "video is already $PR_VCODEC"; return
    fi

    # --- Geometry ---
    local out_h="" res_desc
    if [ "$(( 10#$MAX_HEIGHT ))" -gt 0 ]; then
        if [[ $PR_H =~ ^[0-9]+$ ]]; then
            [ "$PR_H" -gt "$(( 10#$MAX_HEIGHT ))" ] && out_h=$(( 10#$MAX_HEIGHT / 2 * 2 ))
        else
            out_h="'trunc(min(ih,$MAX_HEIGHT)/2)*2'"
        fi
    fi
    if [[ $out_h =~ ^[0-9]+$ ]]; then res_desc="${out_h}p"
    elif [ -n "$out_h" ]; then res_desc="max ${MAX_HEIGHT}p"
    else res_desc="same size"; fi

    build_stream_args
    build_color_args

    # --- Size it has to stay under ---
    # cleaned is 1 when --use-if-cleaned raises that to the original's size
    local give_up=$(( 10#$GIVE_UP_AT )) cleaned=0 cap="${GIVE_UP_AT}% of the source size"
    if [ "$USE_IF_CLEANED" = yes ] && [ "$LEFT_OUT" -gt 0 ] && [ "$give_up" -gt 0 ]; then
        cleaned=1; give_up=100; cap="the source size"
    fi
    if [ -n "$nogain" ] && [ "$cleaned" -eq 0 ]; then
        mark skip "did not shrink enough on an earlier run (see $NOGAIN_LIST)"; return
    fi

    # --- Paths ---
    local src_dir=${src%/*} name=${src##*/} key
    local stem=${name%.*} rel_dir=""
    [[ $rel == */* ]] && rel_dir=${rel%/*}
    # From the full path, not the one inside the input dir: two runs on
    # different libraries can share a temp dir, and with "Season 1/01.mkv" in
    # both they would write to the same temp file
    key=$(path_key "$src"); key=${key:0:8}
    local out_name="${stem}${OUTPUT_SUFFIX}.mkv"
    local final_dir=$src_dir
    [ -n "$OUTPUT_DIR" ] && final_dir="$OUTPUT_DIR${rel_dir:+/$rel_dir}"
    local final_path="$final_dir/$out_name"
    local stage_path="$final_dir/.${out_name}.${key}.part"
    local encode_path=$stage_path
    [ -n "$TEMP_DIR" ] && encode_path="$TEMP_DIR/.${key}_${out_name}.part"
    local replaces_src=0
    [ "$final_path" = "$src" ] && replaces_src=1

    if [ "$replaces_src" -eq 0 ] && [ -e "$final_path" ]; then
        mark skip "output already exists: $final_path"; return
    fi

    printf '  Video : %s %sx%s %s -> HEVC %s, %s-bit, %s %s\n' "$PR_VCODEC" "${PR_W:-?}" "${PR_H:-?}" \
        "${PR_PIXFMT:-}" "$res_desc" "$BIT_DEPTH" "$(quality_label)" "$QUALITY"
    [ "$HDR_CONVERT" -ne 0 ] && printf '  HDR   : %s, %s\n' "$PR_HDR" "$(tonemap_desc)"
    printf '  Audio : %s\n' "$PLAN_AUDIO"
    printf '  Subs  : %s\n' "$PLAN_SUBS"
    if [ "$cleaned" -ne 0 ]; then
        printf '  Size  : used if smaller than the original, since %d track(s) are left out\n' "$LEFT_OUT"
        [ -z "$nogain" ] || printf '  Retry : did not shrink enough on an earlier run, before this applied\n'
    fi

    # The RPU of a Dolby Vision file with no usable base layer is read from
    # the bitstream; CPU decode is the path where that is certain to work
    local attempts=("${ATTEMPTS[@]}") a
    if [ "$PR_KIND" = dv-rpu ]; then
        attempts=()
        for a in "${ATTEMPTS[@]}"; do [ "$a" = gpu ] || attempts+=("$a"); done
    fi

    if [ "$DRY_RUN" -ne 0 ]; then
        printf '  Output: %s\n' "$final_path"
        [ -n "$IN_PROGRESS_DIR" ] && printf '  Waits : %s\n' "$IN_PROGRESS_DIR/${key}_$name"
        case $ORIGINALS in
            archive) printf '  Then  : archive original to %s\n' "$ARCHIVE_DIR/$rel" ;;
            delete)  printf '  Then  : delete original\n' ;;
            keep)    printf '  Then  : keep original\n' ;;
        esac
        [ "$HDR_CONVERT" -ne 0 ] && CNT_TM=$(( CNT_TM + 1 ))
        mark dry "would transcode"
        return
    fi

    # --- Space checks ---
    local limit=0 need have
    [ "$give_up" -gt 0 ] && limit=$(( size * give_up / 100 ))
    need=$(( (limit > 0 ? limit : size) + 536870912 ))
    mkdir -p -- "$final_dir" || { mark fail "could not create $final_dir"; return; }
    have=$(free_bytes "${encode_path%/*}")
    if [[ $have =~ ^[0-9]+$ ]] && [ "$have" -lt "$need" ]; then
        mark skip "not enough free space in ${encode_path%/*} (need ~$(fmt_size "$need"), have $(fmt_size "$have"))"; return
    fi
    if [ -n "$TEMP_DIR" ] && ! same_fs "$TEMP_DIR" "$final_dir"; then
        have=$(free_bytes "$final_dir")
        if [[ $have =~ ^[0-9]+$ ]] && [ "$have" -lt "$need" ]; then
            mark skip "not enough free space in $final_dir (need ~$(fmt_size "$need"), have $(fmt_size "$have"))"; return
        fi
    fi

    # --- Move the original to the in-progress dir ---
    local input=$src
    if [ -n "$IN_PROGRESS_DIR" ]; then
        local wip_path="$IN_PROGRESS_DIR/${key}_$name"
        if [ -e "$wip_path" ]; then mark skip "already in the in-progress dir: $wip_path"; return; fi
        if ! same_fs "$src" "$IN_PROGRESS_DIR"; then
            have=$(free_bytes "$IN_PROGRESS_DIR")
            if [[ $have =~ ^[0-9]+$ ]] && [ "$have" -lt "$size" ]; then
                mark skip "not enough free space in the in-progress dir"; return
            fi
            info "  Copying original to the in-progress dir (different filesystem)..."
        fi
        if ! safe_move "$src" "$wip_path"; then
            [ -e "$src" ] && rm -f -- "$wip_path"
            mark fail "could not move the original to the in-progress dir"; return
        fi
        CLAIM_SRC=$src; CLAIM_WIP=$wip_path
        input=$wip_path
    fi

    # --- Encode ---
    mkdir -p -- "$FFLOG_DIR" 2>/dev/null || true
    local ff_log
    ff_log="$FFLOG_DIR/$(date +%Y%m%d-%H%M%S)_${key}_${stem:0:60}.log"
    local fs_args=()
    [ "$limit" -gt 0 ] && fs_args=(-fs "$limit")
    local marker
    marker="v$VERSION $(enc_name) $(quality_label)=$QUALITY height=${out_h:-source}"
    [ "$HDR_CONVERT" -ne 0 ] && marker+=" sdr=$TM_BACKEND"
    marker+=" $(date +%F)"

    CUR_PARTS=("$encode_path")
    [ "$encode_path" != "$stage_path" ] && CUR_PARTS+=("$stage_path")

    local attempt rc=1 t0=$SECONDS cmd=() n_att=0 vid_args=() enc_extra=() gpu_why=""
    for attempt in "${attempts[@]}"; do
        n_att=$(( n_att + 1 ))
        video_pipeline "$attempt" "$out_h"
        VF+=$(color_tag_vf)
        if [ "$HDR_CONVERT" -ne 0 ]; then
            # A filter_complex output has no input stream behind it, so ffmpeg
            # can't copy the source's HDR / Dolby Vision stream metadata onto
            # the SDR output (which it does with -vf, at least up to 6.1)
            vid_args=(-filter_complex "[0:$PR_VIDX]${VF}[vout]" -map "[vout]")
            enc_extra=("${ENC_HDR_ARGS[@]}")
        else
            vid_args=(-map "0:$PR_VIDX" -vf "$VF")
            enc_extra=()
        fi
        cmd=( "${ENCODE_FFMPEG[@]}" -hide_banner -nostdin -y
              -analyzeduration 100M -probesize 100M
              "${PRE_INPUT[@]}"
              -i "$input"
              "${vid_args[@]}"
              "${MAP_ARGS[@]}"
              "${VIDEO_ENC[@]}" "${enc_extra[@]}"
              "${COLOR_ARGS[@]}"
              -map_metadata 0 -map_chapters 0
              -metadata "$MARKER_TAG=$marker"
              -max_muxing_queue_size 4096
              "${fs_args[@]}"
              -progress pipe:1 -nostats
              -f matroska "$encode_path" )
        info "  Encoding with $(attempt_label "$attempt")"
        { printf '### attempt %d (%s)\n### ' "$n_att" "$attempt"; printf '%q ' "${cmd[@]}"; printf '\n'; } >> "$ff_log"
        run_encode "$ff_log" "$limit" "${cmd[@]}"
        rc=$ENC_RC
        [ "$EARLY_STOP" -ne 0 ] && break
        # ffmpeg catches Ctrl+C / SIGTERM and exits normally with 255. Bash then
        # assumes the child dealt with the signal and does not run our trap,
        # so treat that exit as an interrupt ourselves. grep reads a process
        # substitution so an early exit can't trip pipefail on tail.
        if [ "$rc" -eq 255 ] && grep -qi 'received signal' < <(tail -n 20 "$ff_log" 2>/dev/null || true); then
            on_interrupt
        fi
        [ "$rc" -eq 0 ] && break
        rm -f -- "$encode_path"
        if [ "$n_att" -lt "${#attempts[@]}" ]; then
            gpu_why=$(attempt_error "$ff_log")
            info "  GPU decode failed: ${gpu_why:-ffmpeg gave no reason}"
            info "  Retrying with CPU decode."
            log "gpu decode failed on $rel: ${gpu_why:-no reason given}"
        fi
    done
    local elapsed=$(( SECONDS - t0 ))

    if [ "$EARLY_STOP" -ne 0 ]; then
        EARLY_STOP=0
        rm -f -- "${CUR_PARTS[@]}"; CUR_PARTS=()
        return_claim
        add_nogain "$size" "$rel" "$give_up"
        rm -f -- "$ff_log"
        mark nogain "on track to pass $cap, stopped early after $(fmt_hms "$elapsed"), original kept (will be skipped next time)"
        return
    fi

    if [ "$rc" -ne 0 ]; then
        rm -f -- "${CUR_PARTS[@]}"; CUR_PARTS=()
        return_claim
        printf '%s' "$C_DIM"; { tail -n 4 "$ff_log" 2>/dev/null || true; } | sed 's/^/    /'; printf '%s' "$C_RST"
        mark fail "ffmpeg exited with $rc after $(fmt_hms "$elapsed"). Log: $ff_log"
        return
    fi

    local out_size
    out_size=$(file_size "$encode_path" || printf '0')
    if [ "$limit" -gt 0 ] && [ "$out_size" -ge "$limit" ]; then
        rm -f -- "${CUR_PARTS[@]}"; CUR_PARTS=()
        return_claim
        add_nogain "$size" "$rel" "$give_up"
        rm -f -- "$ff_log"
        mark nogain "output hit $cap, encode stopped, original kept (will be skipped next time)"
        return
    fi
    if ! verify_output "$encode_path" "$PR_DUR_US"; then
        rm -f -- "${CUR_PARTS[@]}"; CUR_PARTS=()
        return_claim
        mark fail "verification failed: $VERIFY_MSG. Log: $ff_log"
        return
    fi

    # --- Bring the output next to its final location ---
    if [ "$encode_path" != "$stage_path" ]; then
        same_fs "$encode_path" "$final_dir" || info "  Copying the new file from the temp dir..."
        if ! mv -f -- "$encode_path" "$stage_path"; then
            rm -f -- "$stage_path"
            local kept="$TEMP_DIR/${key}_${out_name}"
            mv -f -- "$encode_path" "$kept" 2>/dev/null || kept=$encode_path
            CUR_PARTS=()
            return_claim
            mark fail "could not move the new file out of the temp dir; it is kept at $kept"
            return
        fi
    fi
    CUR_PARTS=()   # the staged file is a verified output from here on; never auto-delete it

    # --- Place output and handle the original, in the safe order ---
    ORIG_MSG=""
    if [ "$replaces_src" -ne 0 ]; then
        # Output takes the source's own name: the original has to go first.
        if ! handle_original "$input" "$src" "$rel"; then
            return_claim
            mark fail "$ORIG_MSG. Verified output left at $stage_path"
            return
        fi
        if ! safe_move "$stage_path" "$final_path"; then
            mark fail "$ORIG_MSG, but renaming the output failed. It is at $stage_path"
            return
        fi
    else
        if ! safe_move "$stage_path" "$final_path"; then
            return_claim
            mark fail "could not rename output to $final_path; original untouched, output at $stage_path"
            return
        fi
        if ! handle_original "$input" "$src" "$rel"; then
            return_claim
            mark fail "output is in place, but $ORIG_MSG"
            return
        fi
    fi

    # Keep the log when the GPU decode failed, so the reason can be looked up
    if [ "$n_att" -gt 1 ]; then
        mv -f -- "$ff_log" "${ff_log%.log}_gpu_decode_failed.log" 2>/dev/null || true
    else
        rm -f -- "$ff_log"
    fi
    BYTES_IN=$(( BYTES_IN + size )); BYTES_OUT=$(( BYTES_OUT + out_size ))
    local pct=$(( size > 0 ? out_size * 100 / size : 0 ))
    [ "$HDR_CONVERT" -ne 0 ] && CNT_TM=$(( CNT_TM + 1 ))
    local why=""
    if [ "$cleaned" -ne 0 ] && [ "$out_size" -ge "$(( size * 10#$GIVE_UP_AT / 100 ))" ]; then
        why="over ${GIVE_UP_AT}%, used since $LEFT_OUT track(s) were left out; "
    fi
    mark "done" "$(fmt_size "$size") -> $(fmt_size "$out_size") (${pct}%) in $(fmt_hms "$elapsed"); $why$ORIG_MSG"
}

# ===========================================================================
# Run setup, scan, summary
# ===========================================================================
prepare_run() {
    STATE_DIR="$INPUT_DIR/$STATE_DIR_NAME"
    # Keeps the no-gain list from runs before the rename. Run a library with
    # one version at a time while this happens, since locks live here too.
    if [ "$DRY_RUN" -eq 0 ]; then
        migrate_dir "$INPUT_DIR/$OLD_STATE_DIR_NAME" "$STATE_DIR"
    fi
    LOCK_DIR="$STATE_DIR/locks"
    NOGAIN_LIST="$STATE_DIR/no-gain.list"
    HDR_LOG="$INPUT_DIR/$HDR_LOG_NAME"
    MIN_BYTES=$(size_to_bytes "$LARGER_THAN")

    if [ "$DRY_RUN" -eq 0 ]; then
        mkdir -p -- "$LOCK_DIR" || die "Cannot create $LOCK_DIR"
        mkdir -p -- "$LOG_DIR" "$FFLOG_DIR" 2>/dev/null || warn "Cannot create log dir $LOG_DIR"
        [ "$HAVE_FLOCK" -ne 0 ] || warn "flock not found: running several instances on the same library is not safe."
    fi

    NICE_PREFIX=()
    if [ "$(( 10#$NICE ))" -gt 0 ]; then
        NICE_PREFIX=(nice -n "$NICE")
        command -v ionice >/dev/null 2>&1 && NICE_PREFIX+=(ionice -c2 -n7)
    fi
    # Now the folders are final, so the container can mount them
    build_ff_cmds

    build_encoder_settings
    resolve_tonemap

    [ "$ENCODER" = nvidia ] && ! nvidia_present && warn "No NVIDIA device detected; hevc_nvenc will probably fail."
    if [ "$ENCODER" != cpu ] && [ "$GPU_DECODE" = auto ] && [ "${ATTEMPTS[0]}" = sw ]; then
        warn "This ffmpeg lacks the GPU scaler for $ENCODER; using CPU decode + GPU encode."
    fi
    if [ -n "$IN_PROGRESS_DIR" ] && ! same_fs "$INPUT_DIR" "$IN_PROGRESS_DIR"; then
        warn "The in-progress dir is on a different filesystem: every original will be copied there and back."
    fi
    if [ "$ENCODER" != cpu ] && [ "$(( 10#$QUALITY ))" -lt 18 ]; then
        warn "$(quality_label) $QUALITY on $(enc_name) is very high quality and may barely shrink files. --give-up-at catches those."
    fi
}

scan_files() {
    local d ext prune=() names=() path i key
    local -a order=() sorted_files=() sorted_sizes=()
    for d in "$ARCHIVE_DIR" "$IN_PROGRESS_DIR" "$TEMP_DIR" "$OUTPUT_DIR"; do
        if [[ -n $d && $d == "$INPUT_DIR"/* ]]; then prune+=(-o -path "$(glob_escape "$d")"); fi
    done
    # Unquoted on purpose: EXTENSIONS is a space-separated list
    for ext in $EXTENSIONS; do
        if [ "${#names[@]}" -ne 0 ]; then names+=(-o); fi
        names+=(-iname "*.$ext")
    done
    local not_ours=()
    if [ -n "$OUTPUT_SUFFIX" ]; then not_ours=(! -iname "*${OUTPUT_SUFFIX}.mkv"); fi

    FILES=(); SIZES=()
    while IFS= read -r -d '' path; do
        FILES+=("$path")
        SIZES+=("$(file_size "$path" || printf '0')")
    done < <(find "$INPUT_DIR" -mindepth 1 \
                \( -name '.*' "${prune[@]}" \) -prune -o \
                -type f -size +"${MIN_BYTES}c" \( "${names[@]}" \) "${not_ours[@]}" \
                -print0 2>/dev/null || true)
    TOTAL=${#FILES[@]}
    [ "$TOTAL" -gt 1 ] || return 0

    # Sort index numbers, not the paths themselves, so a path with a tab or
    # newline in it can't break the sort and no NUL-aware sort is needed.
    while IFS=$'\t' read -r _ i; do
        order+=("$i")
    done < <(
        for i in "${!FILES[@]}"; do
            case $ORDER in
                largest|smallest) key=${SIZES[i]} ;;
                *) key=${FILES[i]//[$'\t\n']/ } ;;
            esac
            printf '%s\t%s\n' "$key" "$i"
        done | case $ORDER in
            largest)  sort -t "$(printf '\t')" -k1,1nr ;;
            smallest) sort -t "$(printf '\t')" -k1,1n ;;
            *)        sort -t "$(printf '\t')" -k1,1 ;;
        esac
    )
    for i in "${order[@]}"; do
        sorted_files+=("${FILES[i]}")
        sorted_sizes+=("${SIZES[i]}")
    done
    FILES=("${sorted_files[@]}")
    SIZES=("${sorted_sizes[@]}")
}

print_header() {
    local total_bytes=0 s
    for s in "${SIZES[@]}"; do total_bytes=$(( total_bytes + s )); done
    rule
    printf '  Input dir    : %s\n' "$INPUT_DIR"
    printf '  Candidates   : %d file(s) larger than %s, %s total\n' "$TOTAL" "$(size_label "$LARGER_THAN")" "$(fmt_size "$total_bytes")"
    printf '  ffmpeg       : from podman image %s\n' "$FFMPEG_CONTAINER"
    printf '  Encoder      : %s, %s %s, %s-bit, max height %s\n' "$(enc_name)" "$(quality_label)" "$QUALITY" "$BIT_DEPTH" \
        "$( [ "$(( 10#$MAX_HEIGHT ))" -gt 0 ] && printf '%s\n' "${MAX_HEIGHT}p" || printf '%s\n' source)"
    if [ "$HDR" = skip ]; then
        printf '  HDR          : skip and list them\n'
    elif [ -n "$TM_BACKEND" ]; then
        printf '  HDR          : to SDR BT.709 with %s, curve %s\n' "$TM_BACKEND" "$TM_CURVE"
    else
        printf '  HDR          : %sskip and list them, no working tone mapping filter%s\n' "$C_YEL" "$C_RST"
    fi
    printf '  Originals    : %s\n' "$(desc_originals)"
    printf '  Output       : %s\n' "$(desc_output)"
    [ -n "$TEMP_DIR" ]        && printf '  Temp dir     : %s\n' "$TEMP_DIR"
    [ -n "$IN_PROGRESS_DIR" ] && printf '  In-progress  : %s\n' "$IN_PROGRESS_DIR"
    [ "$LIMIT" -gt 0 ]        && printf '  Limit        : %d file(s)\n' "$LIMIT"
    if [ "$DRY_RUN" -ne 0 ]; then
        printf '  %s*** DRY RUN: nothing will be changed ***%s\n' "$C_YEL" "$C_RST"
    else
        printf '  Run log      : %s\n' "$RUN_LOG"
        printf '  Stop now     : kill %d  (same as Ctrl+C: removes the half-written file)\n' "$$"
        printf '  Stop cleanly : kill -USR1 %d  (finishes the current file)\n' "$$"
    fi
    rule
}

print_summary() {
    local elapsed=$(( SECONDS - RUN_T0 )) f
    printf '\n'
    rule
    printf '  Run finished after %s\n' "$(fmt_hms "$elapsed")"
    rule
    if [ "$DRY_RUN" -ne 0 ]; then
        printf '  Would transcode    : %d\n' "$CNT_DRY"
    else
        printf '  Transcoded         : %d' "$CNT_DONE"
        if [ "$CNT_DONE" -gt 0 ]; then
            printf '   (%s -> %s, saved %s)' "$(fmt_size "$BYTES_IN")" "$(fmt_size "$BYTES_OUT")" "$(fmt_size $(( BYTES_IN - BYTES_OUT )))"
        fi
        printf '\n'
    fi
    [ "$CNT_TM" -gt 0 ] && printf '    of which to SDR  : %d\n' "$CNT_TM"
    printf '  Skipped, HDR       : %d\n' "$CNT_HDR"
    [ "$DRY_RUN" -ne 0 ] || printf '  Did not shrink     : %d\n' "$CNT_NOGAIN"
    printf '  Skipped, other     : %d\n' "$CNT_SKIP"
    printf '  Failed             : %d\n' "$CNT_FAIL"
    for f in "${FAILED_FILES[@]}"; do printf '    %s- %s%s\n' "$C_RED" "$f" "$C_RST"; done
    [ "$CNT_HDR" -gt 0 ] && [ "$DRY_RUN" -eq 0 ] && printf '  HDR log            : %s\n' "$HDR_LOG"
    [ "$DRY_RUN" -ne 0 ] && printf '  %s*** DRY RUN: nothing was changed ***%s\n' "$C_YEL" "$C_RST"
    rule
    log "run finished: done=$CNT_DONE tonemapped=$CNT_TM hdr_skipped=$CNT_HDR nogain=$CNT_NOGAIN skipped=$CNT_SKIP failed=$CNT_FAIL saved=$(( BYTES_IN - BYTES_OUT ))"
}

# Undo whatever the current file left half done: a partial copy from a move,
# half-written output, an original waiting in the in-progress dir, the lock.
cleanup_current() {
    local p
    undo_partial_move
    for p in "${CUR_PARTS[@]}"; do
        if [ -e "$p" ]; then rm -f -- "$p"; info "Removed partial file: $p"; fi
    done
    CUR_PARTS=()
    return_claim
    release_lock
}

# shellcheck disable=SC2317,SC2329  # invoked via trap
on_interrupt() {
    trap '' INT TERM
    printf '\n'
    warn "Interrupted."
    stop_encoder
    cleanup_current
    [ -n "$CUR_REL" ] && log "interrupted during $CUR_REL"
    [ "$STARTED" -ne 0 ] && print_summary
    exit 130
}

# Strict mode stops the script on an unexpected failure. When that happens
# mid-file, clean up the same way Ctrl+C does so nothing is left half done.
# shellcheck disable=SC2317,SC2329  # invoked via trap
on_exit() {
    local rc=$?
    [ "$rc" -ne 0 ] || return 0
    stop_encoder
    if [ "${#CUR_PARTS[@]}" -ne 0 ] || [ -n "$CLAIM_WIP" ] || [ -n "$MOVE_TO" ]; then
        warn "Stopped by an unexpected error (exit $rc) while working on $CUR_REL."
    fi
    cleanup_current
}

# shellcheck disable=SC2317,SC2329  # invoked via trap
on_usr1() {
    STOP_REQUESTED=1
    info "  Stop requested: exiting after the current file."
}

# ===========================================================================
# Main
# ===========================================================================
# ===========================================================================
# Profile commands: --list-profiles, --show-profile, --edit-profile,
# --remove-profile
# ===========================================================================
declare -A SNAPSHOT=() DEFAULTS=()
take_snapshot() {
    local k
    SNAPSHOT=()
    for k in "${SETTING_KEYS[@]}"; do SNAPSHOT[$k]=${!k}; done
}
restore_snapshot() {
    local k
    for k in "${SETTING_KEYS[@]}"; do printf -v "$k" '%s' "${SNAPSHOT[$k]}"; done
}
# The built-in defaults, kept so a profile loaded in the settings screen
# starts from them and not from whatever was on screen
capture_defaults() {
    local k
    for k in "${SETTING_KEYS[@]}"; do DEFAULTS[$k]=${!k}; done
}
restore_defaults() {
    local k
    for k in "${SETTING_KEYS[@]}"; do printf -v "$k" '%s' "${DEFAULTS[$k]}"; done
}

# The folder a profile scans. A subshell, so loading it changes nothing here.
profile_input_dir() { ( load_config "$1" >/dev/null 2>&1; printf '%s' "$INPUT_DIR" ); }

profile_names() {
    local f
    for f in "$CONFIG_DIR"/*.conf; do
        [ -f "$f" ] || continue
        f=${f##*/}; printf '%s\n' "${f%.conf}"
    done
}

key_to_flag() { local f=${1,,}; printf -- '--%s' "${f//_/-}"; }
shown_value() { if [ -n "$1" ]; then printf '%s' "$1"; else printf '(empty)'; fi; }

# Prints the settings that differ from the snapshot, as flags. Returns 1
# when nothing changed.
print_changes() {
    local k n=0
    for k in "${SETTING_KEYS[@]}"; do
        [ "${SNAPSHOT[$k]}" = "${!k}" ] && continue
        printf '  %-22s %s -> %s\n' "$(key_to_flag "$k")" "$(shown_value "${SNAPSHOT[$k]}")" "$(shown_value "${!k}")"
        n=$(( n + 1 ))
    done
    [ "$n" -gt 0 ]
}

settings_changed() {
    local k
    for k in "${SETTING_KEYS[@]}"; do [ "${SNAPSHOT[$k]}" = "${!k}" ] || return 0; done
    return 1
}

need_profile_file() {
    local file
    file=$(profile_path "$1")
    [ -f "$file" ] || die "No profile named '$1' ($file). Make one with --save-profile $1, or see --list-profiles."
    printf '%s' "$file"
}

list_profiles() {
    local name dir n=0
    printf 'Profiles in %s:\n' "$CONFIG_DIR"
    while IFS= read -r name; do
        dir=$(profile_input_dir "$(profile_path "$name")")
        printf '  %-20s %s\n' "$name" "${dir:-(no input dir)}"
        n=$(( n + 1 ))
    done < <(profile_names)
    if [ "$n" -eq 0 ]; then
        printf '  (none yet. Make one with --save-profile NAME.)\n'
    else
        printf '"default" loads by itself when no --profile is given.\n'
    fi
}

show_profile() {
    local file k mark
    file=$(need_profile_file "$1")
    take_snapshot
    load_config "$file"
    normalize_settings
    printf 'Profile %s (%s)\n' "$1" "$file"
    for k in "${SETTING_KEYS[@]}"; do
        mark=" "; [ "${SNAPSHOT[$k]}" = "${!k}" ] || mark="*"
        printf ' %s %-22s %s\n' "$mark" "$(key_to_flag "$k")" "$(shown_value "${!k}")"
    done
    printf '* = differs from the built-in default\n'
}

remove_profile() {
    local file
    file=$(need_profile_file "$1")
    if [ "$ASSUME_YES" -eq 0 ]; then
        [ -t 0 ] || die "--remove-profile asks first, which needs a terminal. Add --yes to remove it without asking."
        ask_yes_no "Remove profile '$1' ($file)?" N || { info "Kept."; return 0; }
    fi
    rm -f -- "$file" || die "Could not remove $file"
    info "Removed profile '$1'."
}

# --edit-profile NAME. With setting flags: change those, save, exit. With
# none: open the settings screen on the profile; Enter saves it back.
edit_profile() {
    local file name=$1 cli_count=${#CLI_SET[@]}
    file=$(need_profile_file "$name")
    PROFILE_NAME=$name; CONFIG_FILE=$file; EXPLICIT_PROFILE=1
    load_config "$file"
    normalize_settings
    take_snapshot
    if [ "$cli_count" -gt 0 ]; then
        apply_cli_settings
        normalize_settings
        if ! print_changes; then info "No changes: '$name' already has those settings."; return 0; fi
        if [ "$DRY_RUN" -ne 0 ]; then info "Dry run: '$name' was not saved."; return 0; fi
        save_config "$file" || die "Could not write $file"
        info "Saved profile '$name'."
        return 0
    fi
    [ -t 0 ] || die "--edit-profile with no setting flags opens the settings screen, which needs a terminal. To change settings from a script, give them as flags: --edit-profile $name --quality 22"
    detect_ffmpeg
    EDIT_MODE=1
    run_menu
}

main() {
    local missing=() cmd
    for cmd in awk sed grep find sort cut df wc tail md5sum date mkdir mv rm; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    [ "${#missing[@]}" -eq 0 ] || die "missing required commands: ${missing[*]}"

    trap on_interrupt INT TERM HUP
    trap on_usr1 USR1
    trap on_usr2 USR2
    trap on_exit EXIT

    capture_defaults
    parse_args "$@"
    adopt_base_profiles
    case $PROFILE_ACTION in
        list)   list_profiles; exit 0 ;;
        show)   show_profile "$PROFILE_TARGET"; exit 0 ;;
        remove) remove_profile "$PROFILE_TARGET"; exit 0 ;;
        edit)   edit_profile "$PROFILE_TARGET"; exit 0 ;;
    esac
    resolve_config
    normalize_settings
    detect_ffmpeg

    if [ -n "$SAVE_PROFILE" ]; then
        save_config "$(profile_path "$SAVE_PROFILE")" || die "Could not save profile $SAVE_PROFILE."
        info "Saved profile '$SAVE_PROFILE' to $(profile_path "$SAVE_PROFILE")"
        PROFILE_NAME=$SAVE_PROFILE
    fi

    if [ "$ASSUME_YES" -ne 0 ] || [ ! -t 0 ]; then
        if ! validate_settings; then
            local e
            for e in "${VALIDATION_ERRORS[@]}"; do err "$e"; done
            printf '%s\n' "See '$PROG --help', or run it in a terminal without --yes to fix these in the settings screen." >&2
            exit 1
        fi
    else
        run_menu
    fi

    prepare_run
    info "Scanning $INPUT_DIR ..."
    scan_files
    print_header
    if [ "$TOTAL" -eq 0 ]; then
        info "Nothing to do: no matching files larger than $(size_label "$LARGER_THAN")."
        exit 0
    fi
    log "run started: $TOTAL candidate(s) in $INPUT_DIR, $(enc_name) $(quality_label)=$QUALITY height=$MAX_HEIGHT originals=$ORIGINALS"

    STARTED=1
    RUN_T0=$SECONDS
    local i
    for i in "${!FILES[@]}"; do
        if [ "$STOP_REQUESTED" -ne 0 ]; then info "Stopping as requested."; break; fi
        if [ "$LIMIT" -gt 0 ] && [ "$(( CNT_DONE + CNT_DRY ))" -ge "$LIMIT" ]; then info "Reached the limit of $LIMIT."; break; fi
        process_file $(( i + 1 )) "${FILES[i]}" "${SIZES[i]}"
    done
    CUR_REL=""

    print_summary
    [ "$CNT_FAIL" -gt 0 ] && exit 1
    exit 0
}

main "$@"
