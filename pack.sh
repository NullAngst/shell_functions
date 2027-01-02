#!/usr/bin/env bash
#
# pack - squeeze a file or folder into the smallest archive it can, check the
# archive by unpacking it again, and only then offer to delete the original.
# unpack opens everything this makes.
#
# Usage: pack [options] <file|directory> [more...]    (pack -h for the options)
#        pack [options]                     opens a screen with all the settings
#
# Smallest is zpaq -m5. Fast runs xz and bzip3 and keeps the smaller one.
# Everything goes through tar first, since zpaq drops symlinks and owners
# without a word.
#
# Exit status: 0 if every target was packed, 1 otherwise, 2 on usage errors.
#
# Tools: tar, find, sha256sum, awk, sort, df and the like, plus zpaq for
# smallest and xz (XZ Utils) or bzip3 for fast. gpg only for -e.

# Strict mode and exit would leak into the calling shell, so refuse to be sourced.
(return 0 2>/dev/null) && { printf 'pack: run this as a command, do not source it\n' >&2; return 1; }

set -euo pipefail
shopt -s inherit_errexit
# An exported CDPATH can send cd to a different folder of the same name
unset CDPATH

readonly MIB=1048576
readonly GIB=1073741824
# zpaq -m5 splits its input into 64 MiB blocks, one thread each
readonly ZPAQ_BLOCK_MIB=64
# RAM per thread in MiB, measured, with a little room on top
readonly ZPAQ_THREAD_MIB=900
readonly XZ_THREAD_MIB=1300
# bzip3 takes about 5 times its block size, and 511 is its largest block
readonly BZIP3_RAM_FACTOR=5
readonly BZIP3_MAX_BLOCK=511
# The estimate looks at 16 pieces of 256 KiB from across the data
readonly SAMPLE_PIECES=16
readonly SAMPLE_PIECE=262144
readonly MAX_PARTS=999
# Same as pw_manager. The password goes in through file descriptor 3, since
# an argument would show up in ps.
readonly GPG_COMMON=(--batch --yes --quiet --pinentry-mode loopback --no-symkey-cache --passphrase-fd 3)
readonly GPG_SYM=(--symmetric --cipher-algo AES256 --s2k-digest-algo SHA512 --s2k-count 65011712 -z 0)

# Answers. Empty means nobody has said yet.
mode=""       # max | fast
inner=""      # checksums inside the archive: 1 | 0
outer=""      # checksum of the archive: 1 | 0
del=""        # delete the original: 1 | 0
encrypt=0
split_bytes=0
split_text=""  # the size as it was typed
outdir=""
threads=0
assume_yes=0
dry=0
verbose=0

# What the cleanup has to undo
SCRATCH=""    # small files for the estimate, in $TMPDIR
WORK=""       # the work folder next to the output
PLACED=()     # finished files already moved into place, while that's going on
JOBS=()       # process groups still running
PASSWORD=""

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RED=$'\e[31m'; C_YEL=$'\e[33m'; C_CYN=$'\e[36m'; C_BLD=$'\e[1m'; C_RST=$'\e[0m'
else
    C_RED=""; C_YEL=""; C_CYN=""; C_BLD=""; C_RST=""
fi

HAVE_ZPAQ=0; HAVE_XZ=0; HAVE_BZIP3=0

usage() {
    cat <<'EOF'
Usage: pack [options] <file|directory> [more...]
       pack [options]

Packs each target into an archive next to it, checks the archive by unpacking
it again, then asks if you want the original deleted. It asks about anything
you don't set with a flag.

With no file or folder, it opens a screen with all the settings, where you
type a number to change one. Options you give are already filled in.

  -m        smallest (zpaq), slow to pack and just as slow to unpack
  -f        fast (xz and bzip3, whichever comes out smaller)
  -i / -I   put checksums of the files inside the archive / don't
  -a / -A   write a checksum of the archive itself / don't
  -D / -k   delete the original once the archive is checked / keep it
  -e        encrypt with a password
  -s SIZE   split into parts of SIZE, like 700MB or 4G. A plain number is GiB.
  -o DIR    put the archive in DIR
  -t N      threads (default: every core, or fewer if RAM is short)
  -y        smallest, both checksums, keep the original, for anything not set
  -n        dry run: show sizes and estimates, change nothing
  -v        show the output of the tools it runs
  -h        this help

Examples
  pack
  pack ~/Projects/docs
  pack -f -i -A -k notes.txt
  pack -y -s 4G -o /mnt/usb ~/Videos/raw
EOF
}

err()  { printf 'pack: %s\n' "$*" >&2; }
info() { printf '%s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
# usage_error MESSAGE: exits 2
usage_error() { err "$*"; exit 2; }

# ---------------------------------------------------------------------------
# Cleaning up
# ---------------------------------------------------------------------------
stop_jobs() {
    local j
    for j in "${JOBS[@]}"; do
        kill -TERM -- "-$j" 2>/dev/null || true
    done
    for j in "${JOBS[@]}"; do
        wait "$j" 2>/dev/null || true
    done
    JOBS=()
}

drop_work() {
    [ -z "$WORK" ] || rm -rf -- "$WORK"
    WORK=""
}

# shellcheck disable=SC2317,SC2329  # called by the EXIT trap
cleanup() {
    local p
    trap '' HUP INT TERM
    stop_jobs
    for p in "${PLACED[@]}"; do rm -f -- "$p"; done
    PLACED=()
    drop_work
    [ -z "$SCRATCH" ] || rm -rf -- "$SCRATCH"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'printf "\n" >&2; exit 130' INT
trap 'exit 143' TERM

# Run one or more commands at the same time, each in a process group of its
# own, and wait. bash only runs a trap once the command in the foreground is
# done, and zpaq can take hours, so a plain `kill` would otherwise do nothing
# until then. Each argument is the name of a function.
run_jobs() {
    local f rc=0 j
    for f in "$@"; do
        set -m
        "$f" </dev/null &
        JOBS+=("$!")
        set +m
    done
    for j in "${JOBS[@]}"; do
        wait "$j" || rc=1
    done
    JOBS=()
    return "$rc"
}

# quietly CMD...: hide a tool's output unless -v, but show the end of it when
# the tool fails
quietly() {
    if [ "$verbose" -eq 1 ]; then
        "$@"
        return
    fi
    if "$@" >"$WORK/log.$1" 2>&1; then
        return 0
    fi
    tail -n 5 "$WORK/log.$1" >&2
    return 1
}

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------
fmt_size() {
    LC_ALL=C awk -v b="$1" 'BEGIN {
        if (b < 1024)            printf "%d B", b
        else if (b < 1048576)    printf "%.1f KiB", b / 1024
        else if (b < 1073741824) printf "%.1f MiB", b / 1048576
        else                     printf "%.1f GiB", b / 1073741824
    }'
}

fmt_time() {
    LC_ALL=C awk -v s="$1" 'BEGIN {
        if (s < 10)        printf "under 10 s"
        else if (s < 90)   printf "about %d s", s
        else if (s < 5400) printf "about %d min", s / 60 + 0.5
        else               printf "about %.1f hours", s / 3600
    }'
}

# calc EXPRESSION: awk arithmetic, since bash has no fractions. Only ever
# called with numbers this script worked out itself.
calc() { LC_ALL=C awk "BEGIN { printf \"%.3f\", $1 }"; }
whole() { LC_ALL=C awk "BEGIN { printf \"%.0f\", $1 }"; }

file_size() { local n; n=$(wc -c <"$1") && printf '%s' "$(( n ))"; }

# "700MB" -> bytes. Same rule as media_transcode: a plain number is GiB, and
# both count in 1024s.
parse_size() {
    local v=${1,,} unit
    [[ $v =~ ^[[:space:]]*([0-9]+(\.[0-9]+)?)[[:space:]]*([a-z]*)[[:space:]]*$ ]] || return 1
    case ${BASH_REMATCH[3]} in
        m|mb|mib)    unit=$MIB ;;
        ""|g|gb|gib) unit=$GIB ;;
        *) return 1 ;;
    esac
    unit=$(whole "${BASH_REMATCH[1]} * $unit")
    [ "$unit" -gt 0 ] || return 1
    printf '%s' "$unit"
}

valid_threads() { [[ $1 =~ ^0*[1-9][0-9]{0,3}$ ]]; }

cores() {
    local n
    n=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null) || n=1
    [[ $n =~ ^[1-9][0-9]*$ ]] || n=1
    printf '%s' "$n"
}

free_ram_mib() {
    local kb
    kb=$(awk '/^MemAvailable:/ { print $2; exit }' /proc/meminfo 2>/dev/null) || kb=""
    [[ $kb =~ ^[0-9]+$ ]] || kb=$(( 2048 * 1024 ))
    printf '%s' "$(( kb / 1024 ))"
}

# fit_threads MIB_PER_THREAD [RAM_TO_LEAVE]: -t wins, otherwise every core
# that there's RAM for, and never less than one
fit_threads() {
    local n ram
    if [ "$threads" -gt 0 ]; then printf '%s' "$threads"; return; fi
    ram=$(( ($(free_ram_mib) - ${2:-0}) / $1 ))
    n=$(cores)
    [ "$n" -le "$ram" ] || n=$ram
    [ "$n" -ge 1 ] || n=1
    printf '%s' "$n"
}

# bzip3's block in MiB for SIZE bytes: all of it in one block if it fits in
# bzip3's limit and a third of the free RAM
bzip3_block() {
    local b=$(( $1 / MIB + 1 )) ram
    ram=$(( $(free_ram_mib) / 3 / BZIP3_RAM_FACTOR ))
    [ "$b" -le "$ram" ] || b=$ram
    [ "$b" -le "$BZIP3_MAX_BLOCK" ] || b=$BZIP3_MAX_BLOCK
    [ "$b" -ge 1 ] || b=1
    printf '%s' "$b"
}

# A name that starts with - could pass for an option
plain_name() { case $1 in -*) printf './%s' "$1" ;; *) printf '%s' "$1" ;; esac; }

ask() {
    local a
    printf '%s' "$1" >&2
    IFS= read -r a || { printf '\n' >&2; a=""; }
    printf '%s' "$a"
}

# ask_yn QUESTION DEFAULT(1|0): prints 1 or 0
ask_yn() {
    local a hint="[y/N]"
    [ "$2" -eq 0 ] || hint="[Y/n]"
    while true; do
        a=$(ask "$1 $hint: ")
        case ${a,,} in
            "")    printf '%s' "$2"; return ;;
            y|yes) printf 1; return ;;
            n|no)  printf 0; return ;;
        esac
        # For a question that deletes, anything but yes is a no
        [ "$2" -eq 1 ] || { printf 0; return; }
        printf '  Please answer y or n.\n' >&2
    done
}

# How to get a missing tool. Only the two systems where the package is known
# to go by this name get a command.
install_hint() {
    if have apt-get; then printf 'sudo apt-get install %s' "$1"
    elif have zypper; then printf 'sudo zypper install %s' "$1"
    else printf 'install the %s package' "$1"; fi
}

find_tools() {
    local c missing=()
    for c in tar find sha256sum awk sed sort cmp tee xargs df mktemp dd cat cp tr tail wc mv rm; do
        have "$c" || missing+=("$c")
    done
    [ "$encrypt" -eq 0 ] || have gpg || missing+=(gpg)
    [ "$split_bytes" -eq 0 ] || have split || missing+=(split)
    if [ "${#missing[@]}" -ne 0 ]; then
        err "missing required commands: ${missing[*]}"
        exit 1
    fi
    if have zpaq; then HAVE_ZPAQ=1; fi
    if have bzip3; then HAVE_BZIP3=1; fi
    # BusyBox has an xz that can only unpack
    if have xz && [[ $(xz --version 2>/dev/null || true) == *"XZ Utils"* ]]; then HAVE_XZ=1; fi
}

can_fast() { [ "$HAVE_XZ" -eq 1 ] || [ "$HAVE_BZIP3" -eq 1 ]; }

# ---------------------------------------------------------------------------
# Targets
# ---------------------------------------------------------------------------
# One entry per target, all with the same index
T_PATH=()     # real absolute path
T_PARENT=(); T_NAME=()
T_FILES=(); T_BYTES=(); T_ENTRIES=()
T_LIST=()     # the list of its files and their sizes, in $SCRATCH
LISTS=0       # how many of those were made so far

# Anything mounted at or below a folder would be packed along with it, and
# deleting the folder would reach into that disk
has_mount() {
    local mp
    [ -r /proc/mounts ] || return 1
    while read -r _ mp _; do
        # Spaces and the like are written as \040
        mp=$(printf '%b' "$mp")
        case $mp in "$1"|"$1"/*) return 0 ;; esac
    done </proc/mounts
    return 1
}

# add_target ARG: check it and add it to the T_ arrays
add_target() {
    local arg=$1 path parent name p list home
    while [ "${#arg}" -gt 1 ] && [ "${arg%/}" != "$arg" ]; do arg=${arg%/}; done

    if [ -L "$arg" ]; then err "'$arg' is a symlink, give the file or folder it leads to"; return 1; fi
    if [ -d "$arg" ]; then
        path=$(cd -- "$arg" 2>/dev/null && pwd -P) || { err "can't open '$arg'"; return 1; }
    elif [ -f "$arg" ]; then
        parent=$(cd -- "$(dirname -- "$arg")" && pwd -P) || { err "can't open the folder '$arg' is in"; return 1; }
        path="${parent%/}/$(basename -- "$arg")"
    elif [ -e "$arg" ]; then err "'$arg' is not a regular file or folder"; return 1
    else err "'$arg' doesn't exist"; return 1; fi

    if [ "$path" = / ]; then err "won't pack /"; return 1; fi
    home=$(cd -- "${HOME:-/nonexistent}" 2>/dev/null && pwd -P) || home=""
    case "$home/" in
        "$path"/*) err "won't pack '$path', your home folder is in it"; return 1 ;;
    esac
    if [ -d "$path" ] && has_mount "$path"; then
        err "'$path' is a mounted disk or has one mounted inside. Unmount it first, or pack the folders in it one by one."
        return 1
    fi
    for p in "${T_PATH[@]}"; do
        if [ "$p" = "$path" ]; then err "'$path' is given twice"; return 1; fi
    done
    if [ -n "$outdir" ]; then
        case "$outdir/" in "$path"/*) err "the archive of '$path' can't go inside it"; return 1 ;; esac
    fi

    parent=$(dirname -- "$path"); name=$(basename -- "$path")
    LISTS=$((LISTS + 1))
    list="$SCRATCH/list.$LISTS"

    # Everything has to be readable before any work starts. find complains
    # about folders itself, files need a look each.
    # shellcheck disable=SC2016  # expands in the sh it starts
    if ! find "$path" -type f -exec sh -c '
            for f; do [ -r "$f" ] || { printf "pack: no permission to read %s\n" "$f" >&2; exit 1; }; done
        ' sh {} + ; then
        err "can't read all of '$path'"
        return 1
    fi
    # "SIZE /PATH" per file. wc also adds totals, which have no slash. A name
    # with a line break makes an extra line and misses out on the sample,
    # which does no harm.
    find "$path" -type f -exec wc -c {} + >"$list" || { err "can't read all of '$path'"; return 1; }

    T_PATH+=("$path"); T_PARENT+=("$parent"); T_NAME+=("$name"); T_LIST+=("$list")
    T_BYTES+=("$(LC_ALL=C awk '/^ *[0-9]+ \// { s += $1 } END { printf "%.0f", s }' "$list")")
    T_FILES+=("$(count_entries "$path" -type f)")
    T_ENTRIES+=("$(count_entries "$path")")
}

# drop_target N: the ones after it move up
drop_target() {
    local i=$1
    unset "T_PATH[i]" "T_PARENT[i]" "T_NAME[i]" "T_FILES[i]" "T_BYTES[i]" "T_ENTRIES[i]" "T_LIST[i]"
    T_PATH=("${T_PATH[@]}"); T_PARENT=("${T_PARENT[@]}"); T_NAME=("${T_NAME[@]}")
    T_FILES=("${T_FILES[@]}"); T_BYTES=("${T_BYTES[@]}"); T_ENTRIES=("${T_ENTRIES[@]}")
    T_LIST=("${T_LIST[@]}")
}

# Counted by the NULs, so a line break in a name doesn't count twice
count_entries() {
    local n
    n=$(find "$@" -print0 | tr -cd '\000' | wc -c)
    printf '%s' "$(( n ))"
}

# About how big the tar gets: 512 bytes of header per entry, and contents
# padded to 512
tar_bytes() { printf '%s' "$(( T_BYTES[$1] + T_ENTRIES[$1] * 1024 + 10240 ))"; }

# how_big N: "12 files, 3.1 MiB"
how_big() {
    if [ -d "${T_PATH[$1]}" ]; then
        if [ "${T_FILES[$1]}" -eq 1 ]; then printf '1 file, '; else printf '%s files, ' "${T_FILES[$1]}"; fi
    fi
    fmt_size "${T_BYTES[$1]}"
}
describe() { info "${T_NAME[$1]}: $(how_big "$1")"; }

total_bytes() {
    local i n=0
    for i in "${!T_PATH[@]}"; do n=$(( n + T_BYTES[i] )); done
    printf '%s' "$n"
}

# ---------------------------------------------------------------------------
# Estimate
# ---------------------------------------------------------------------------
# timed CMD...: run it and print the seconds it took
timed() {
    local TIMEFORMAT=%R LC_ALL=C
    { time "$@" >/dev/null 2>&1 || true; } 2>&1
}

# take_sample N OUT: pieces from evenly spread places in target N's files
take_sample() {
    local i=$1 out=$2 list=${T_LIST[$1]} off len f
    : >"$out"
    LC_ALL=C awk -v total="${T_BYTES[i]}" -v pieces="$SAMPLE_PIECES" -v piece="$SAMPLE_PIECE" \
        -v whole="$SCRATCH/whole" -v part="$SCRATCH/part" '
        BEGIN {
            printf "" >whole; printf "" >part
            all = (total <= pieces * piece); k = 0
        }
        /^ *[0-9]+ \// {
            size = $1; name = substr($0, index($0, "/"))
            a = pos; b = pos + size; pos = b
            if (size == 0) next
            if (all) { print name >whole; next }
            # Windows are in order, so skip the ones that are behind us
            while (k < pieces && int((2 * k + 1) * total / (2 * pieces)) + piece <= a) k++
            for (j = k; j < pieces; j++) {
                s = int((2 * j + 1) * total / (2 * pieces)); e = s + piece
                if (s >= b) break
                if (s < a) s = a
                if (e > b) e = b
                if (s == a && e == b) print name >whole
                else printf "%.0f %.0f %s\n", s - a, e - s, name >part
            }
        }' "$list"
    tr '\n' '\000' <"$SCRATCH/whole" | xargs -0 cat -- 2>/dev/null >>"$out" || true
    while read -r off len f; do
        # Rounded to 4 KiB, so dd can seek there in one go
        dd if="$f" bs=4096 skip="$(( off / 4096 ))" count="$(( len / 4096 + 1 ))" 2>/dev/null >>"$out" || true
    done <"$SCRATCH/part"
}

# Totals over every target, for the menu
EST_MAX_BYTES=0; EST_FAST_BYTES=0; EST_MAX_SECS=0; EST_FAST_SECS=0

# estimate N: adds target N to the totals. The factors come from comparing
# samples with full runs on text, programs, source code and a mix: zpaq ends
# up at about 85% of the better of the other two, and xz is slower on real
# data than on a sample, since its dictionary fills up.
estimate() {
    local i=$1 s="$SCRATCH/sample" mib size best t_xz=0 t_bz=0 t_z=0 n blocks waves ratio fast
    take_sample "$i" "$s"
    size=$(file_size "$s")
    [ "$size" -gt 0 ] || return 0
    mib=$(LC_ALL=C awk "BEGIN { printf \"%.6f\", ${T_BYTES[i]} / $MIB }")
    best=$size
    if [ "$HAVE_XZ" -eq 1 ]; then
        rm -f -- "$s.xz"
        t_xz=$(timed xz -9e -k -- "$s")
        n=$(file_size "$s.xz"); [ "$n" -ge "$best" ] || best=$n
    fi
    if [ "$HAVE_BZIP3" -eq 1 ]; then
        t_bz=$(timed bzip3 -e -f -b 8 "$s" "$s.bz3")
        n=$(file_size "$s.bz3"); [ "$n" -ge "$best" ] || best=$n
    fi
    ratio=$(calc "$best / $size")
    fast=$(whole "$ratio * ${T_BYTES[i]} + 200")
    EST_FAST_BYTES=$(( EST_FAST_BYTES + fast ))
    # Seconds per MiB, then per run. bzip3 takes as long to unpack again.
    n=$(fit_threads "$XZ_THREAD_MIB")
    EST_FAST_SECS=$(calc "$EST_FAST_SECS + 1 + $t_bz / ($size / $MIB) * $mib \
        + (($t_xz * 1.7 / $n > $t_bz) ? $t_xz * 1.7 / $n : $t_bz) / ($size / $MIB) * $mib")

    [ "$HAVE_ZPAQ" -eq 1 ] || return 0
    dd if="$s" of="$SCRATCH/z" bs=65536 count=16 2>/dev/null
    rm -f -- "$SCRATCH/z.zpaq"
    t_z=$(cd -- "$SCRATCH" && timed zpaq a z.zpaq z -m5 -t1)
    n=$(file_size "$SCRATCH/z")
    blocks=$(whole "int(($mib + $ZPAQ_BLOCK_MIB - 0.001) / $ZPAQ_BLOCK_MIB)")
    [ "$blocks" -ge 1 ] || blocks=1
    waves=$(( (blocks + $(fit_threads "$ZPAQ_THREAD_MIB") - 1) / $(fit_threads "$ZPAQ_THREAD_MIB") ))
    # Twice, since checking means unpacking it
    EST_MAX_SECS=$(calc "$EST_MAX_SECS + 2 * 1.1 * $t_z / ($n / $MIB) \
        * (($mib < $ZPAQ_BLOCK_MIB) ? $mib : $waves * $ZPAQ_BLOCK_MIB)")
    if [ "$(whole "$ratio * 100")" -ge 95 ]; then
        EST_MAX_BYTES=$(( EST_MAX_BYTES + fast ))
    else
        EST_MAX_BYTES=$(( EST_MAX_BYTES + $(whole "$fast * 0.85") ))
    fi
}

# Takes a few seconds, so only when something that matters has changed
EST_FOR=""
work_out_estimates() {
    local i key=$threads
    for i in "${!T_PATH[@]}"; do key+=":${T_BYTES[i]}:${T_PATH[i]}"; done
    [ "$key" != "$EST_FOR" ] || return 0
    EST_MAX_BYTES=0; EST_FAST_BYTES=0; EST_MAX_SECS=0; EST_FAST_SECS=0
    for i in "${!T_PATH[@]}"; do estimate "$i"; done
    EST_FOR=$key
}

fast_tools() {
    if [ "$HAVE_XZ" -eq 0 ]; then printf 'bzip3'
    elif [ "$HAVE_BZIP3" -eq 0 ]; then printf 'xz'
    else printf 'xz or bzip3'; fi
}

hardly_shrinks() {
    local total
    can_fast || return 1
    total=$(total_bytes)
    [ "$total" -gt "$MIB" ] && [ "$EST_FAST_BYTES" -gt "$(whole "$total * 0.95")" ]
}
readonly HARDLY_SHRINKS="This is mostly compressed already, so don't expect it to shrink much."

# est_columns BYTES SECONDS: empty while there's nothing to pack yet
est_columns() {
    [ "${#T_PATH[@]}" -ne 0 ] || return 0
    printf 'about %-10s  %-15s ' "$(fmt_size "$1")" "$(fmt_time "$2")"
}

show_estimates() {
    work_out_estimates
    printf '\n'
    if [ "$HAVE_ZPAQ" -eq 1 ]; then
        printf '  1  smallest   %-12s %sslow to unpack too\n' \
            zpaq "$(est_columns "$EST_MAX_BYTES" "$EST_MAX_SECS")"
    else
        printf '  1  smallest   zpaq         not installed: %s\n' "$(install_hint zpaq)"
    fi
    if can_fast; then
        printf '  2  fast       %-12s %s\n' "$(fast_tools)" "$(est_columns "$EST_FAST_BYTES" "$EST_FAST_SECS")"
    else
        printf '  2  fast       not installed: %s\n' "$(install_hint 'xz bzip3')"
    fi
    printf '\n'
    if hardly_shrinks; then
        info "$HARDLY_SHRINKS"
        printf '\n'
    fi
}

# ---------------------------------------------------------------------------
# Questions
# ---------------------------------------------------------------------------
need_zpaq() {
    [ "$HAVE_ZPAQ" -eq 1 ] || { err "smallest needs zpaq: $(install_hint zpaq). Or use -f."; exit 1; }
}
need_fast() {
    can_fast || { err "fast needs xz or bzip3: $(install_hint 'xz bzip3')"; exit 1; }
}

# Fails if they'd rather not pick
ask_mode() {
    local a d=1
    [ "$mode" != fast ] || d=2
    if [ "$HAVE_ZPAQ" -eq 0 ] && ! can_fast; then need_fast; fi
    [ "$HAVE_ZPAQ" -eq 1 ] || d=2
    while true; do
        a=$(ask "Which one? [$d]: ")
        case ${a:-$d} in
            1) [ "$HAVE_ZPAQ" -eq 1 ] && { mode=max; return; }
               printf '  zpaq isn'\''t installed.\n' >&2 ;;
            2) can_fast && { mode=fast; return; }
               printf '  Neither xz nor bzip3 is installed.\n' >&2 ;;
            q|Q) return 1 ;;
            *) printf '  Please enter 1 or 2, or q to leave.\n' >&2 ;;
        esac
    done
}

ask_password() {
    local a b
    while true; do
        printf 'Password for the archive: ' >&2; IFS= read -r -s a || { printf '\n' >&2; exit 1; }
        printf '\nAgain: ' >&2;                  IFS= read -r -s b || { printf '\n' >&2; exit 1; }
        printf '\n' >&2
        if [ -z "$a" ]; then printf '  It can'\''t be empty.\n' >&2
        elif [ "$a" != "$b" ]; then printf '  Those two don'\''t match.\n' >&2
        else PASSWORD=$a; return; fi
    done
}

ask_everything() {
    local missing=()
    if [ "$assume_yes" -eq 1 ]; then
        mode=${mode:-max}; inner=${inner:-1}; outer=${outer:-1}; del=${del:-0}
    fi
    if [ ! -t 0 ]; then
        [ -n "$mode" ]  || missing+=("-m or -f")
        [ -n "$inner" ] || missing+=("-i or -I")
        [ -n "$outer" ] || missing+=("-a or -A")
        [ -n "$del" ]   || missing+=("-D or -k")
        if [ "${#missing[@]}" -ne 0 ]; then
            usage_error "there's no terminal to ask on, so it needs $(IFS=';'; printf '%s' "${missing[*]}" | sed 's/;/, /g'), or -y"
        fi
        [ "$encrypt" -eq 0 ] || usage_error "-e has to ask for the password on a terminal"
    fi
    case $mode in
        max)  need_zpaq ;;
        fast) need_fast ;;
        *)    show_estimates; ask_mode || exit 1 ;;
    esac
    [ -n "$inner" ] || inner=$(ask_yn "Put checksums of the files inside the archive?" 1)
    [ -n "$outer" ] || outer=$(ask_yn "Write a checksum of the archive itself?" 1)
    [ "$encrypt" -eq 0 ] || ask_password
}

# ---------------------------------------------------------------------------
# Packing one target. These are set by pack_one and read by the jobs.
# ---------------------------------------------------------------------------
cur=0           # index of the target
member=""       # name of the tar, also the name zpaq stores
archive=""      # the packed file in the work folder
ext=""          # xz | bz3 | zpaq

# sums PARENT NAME: a sorted "HASH  PATH" line for every file, as sha256sum
# writes them. unpack makes the same list to compare.
sums() {
    (
        cd -- "$1" || exit 1
        find "$(plain_name "$2")" -type f -exec sha256sum {} + | LC_ALL=C sort -k 2
    )
}

# What a list of files can't show: folders, symlinks and where they lead
layout() {
    (
        cd -- "$1" || exit 1
        # shellcheck disable=SC2016  # expands in the sh it starts
        find "$(plain_name "$2")" ! -type f -exec sh -c '
            for p; do
                if [ -L "$p" ]; then printf "l %s -> %s\0" "$p" "$(readlink "$p")"
                elif [ -d "$p" ]; then printf "d %s\0" "$p"
                else printf "o %s\0" "$p"; fi
            done' sh {} + | tr '\n\000' '\001\n' | LC_ALL=C sort | sha256sum
    )
}

job_sums() {
    sums "${T_PARENT[cur]}" "${T_NAME[cur]}" >"$WORK/sums" || return 1
    layout "${T_PARENT[cur]}" "${T_NAME[cur]}" >"$WORK/layout" || return 1
}

# The checksums live in another folder than the files, and BusyBox tar only
# takes one -C. So they get a small tar of their own, and the tar of the files
# goes right behind it, once the empty blocks that end a tar are cut off.
tar_all() {
    local n=0
    if [ "$inner" -eq 1 ]; then
        mkdir -- "$WORK/in" && cp -- "$WORK/sums" "$WORK/in/${T_NAME[cur]}.sha256" || return 1
        tar -cf "$WORK/in.tar" -C "$WORK/in" "$(plain_name "${T_NAME[cur]}.sha256")" || return 1
        n=$(( $(file_size "$WORK/in.tar") / 512 ))
        while [ "$n" -gt 1 ] && [ "$(dd if="$WORK/in.tar" bs=512 skip="$((n - 1))" count=1 2>/dev/null \
            | tr -d '\000' | wc -c)" -eq 0 ]; do
            n=$((n - 1))
        done
        dd if="$WORK/in.tar" bs=512 count="$n" 2>/dev/null || return 1
    fi
    tar -cf - -C "${T_PARENT[cur]}" "$(plain_name "${T_NAME[cur]}")"
}

# The hash is taken from what tar writes, before it touches the disk, so a
# bad write shows up in the check as well
job_tar() {
    tar_all | tee -- "$WORK/$member" | sha256sum >"$WORK/tar.hash"
}

job_xz() {
    local n
    n=$(fit_threads "$XZ_THREAD_MIB" "$(( $(bzip3_block "$(file_size "$WORK/$member")") * BZIP3_RAM_FACTOR ))")
    quietly_to "$WORK/a.xz" xz -9e -T"$n" -c -- "$WORK/$member"
}

job_bzip3() {
    quietly_to "$WORK/a.bz3" bzip3 -e -b "$(bzip3_block "$(file_size "$WORK/$member")")" -c "$WORK/$member"
}

# zpaq reads * and ? in names as patterns, so it only sees safe ones
job_zpaq() {
    cd -- "$WORK" || return 1
    quietly zpaq a a.zpaq "$member" -m5 -t"$(fit_threads "$ZPAQ_THREAD_MIB")"
}

quietly_to() {
    local out=$1; shift
    "$@" >"$out"
}

job_encrypt() {
    gpg "${GPG_SYM[@]}" "${GPG_COMMON[@]}" -o "$archive.gpg" -- "$archive" 3< <(printf '%s' "$PASSWORD")
}

job_split() {
    split -b "$split_bytes" -a 3 -- "$archive" "$WORK/part."
}

# Goes through the finished files the way unpack would, and hashes the tar
# that comes out
job_check() {
    local f=$WORK/joined
    if [ "${#parts[@]}" -gt 1 ]; then cat -- "${parts[@]}" >"$f" || return 1; else f=${parts[0]}; fi
    if [ "$encrypt" -eq 1 ]; then
        gpg -d "${GPG_COMMON[@]}" -o "$WORK/plain" -- "$f" 3< <(printf '%s' "$PASSWORD") || return 1
        f=$WORK/plain
    fi
    case $ext in
        xz)  xz -dc -- "$f" | sha256sum >"$WORK/check.hash" ;;
        bz3) bzip3 -d -c "$f" | sha256sum >"$WORK/check.hash" ;;
        zpaq)
            [ "$f" = "$WORK/a.zpaq" ] || mv -- "$f" "$WORK/a.zpaq" || return 1
            cd -- "$WORK" || return 1
            quietly zpaq x a.zpaq -to out -t"$(fit_threads "$ZPAQ_THREAD_MIB")" || return 1
            sha256sum <"out/$member" >"$WORK/check.hash" ;;
    esac
}

# keep_smallest FILE...: leaves the smallest one and sets archive and ext
keep_smallest() {
    local f best=""
    for f in "$@"; do
        [ -s "$f" ] || continue
        if [ -z "$best" ] || [ "$(file_size "$f")" -lt "$(file_size "$best")" ]; then best=$f; fi
    done
    [ -n "$best" ] || return 1
    for f in "$@"; do
        if [ "$f" != "$best" ]; then rm -f -- "$f"; fi
    done
    archive=$best
    ext=${best##*.}
}

free_bytes() {
    # The number before the percentage, wherever a name with a space in it
    # has pushed the columns to
    LC_ALL=C df -P -k -- "$1" | awk 'NR == 2 {
        for (i = 2; i <= NF; i++) if ($i ~ /^[0-9]+%$/) { printf "%.0f", $(i - 1) * 1024; exit }
    }'
}

# Is any file that NAME.tar.EXT could turn into there already?
taken() {
    local p
    for p in "$1" "$1.sha256" "$1.001"; do
        if [ -e "$p" ] || [ -L "$p" ]; then return 0; fi
    done
    return 1
}

# Sets by pack_one, used at the end to delete
DONE=()
parts=()

pack_one() {
    cur=$1
    local out=${outdir:-${T_PARENT[cur]}} name=${T_NAME[cur]} need space times=2 jobs=() how n base size suffix p i width pct

    size=$(tar_bytes "$cur")
    if [ "$encrypt" -eq 1 ] || [ "$split_bytes" -gt 0 ]; then times=3; fi
    need=$(( size * times ))
    space=$(free_bytes "$out") || space=""
    if [[ $space =~ ^[0-9]+$ ]] && [ "$space" -lt "$need" ]; then
        err "'$name' needs up to $(fmt_size "$need") free in '$out' while it works, and there's $(fmt_size "$space"). -o can put it somewhere else."
        return 1
    fi
    if ! WORK=$(mktemp -d "${out%/}/.pack.XXXXXX"); then
        WORK=""
        err "can't write to '$out'. -o can put the archive somewhere else."
        return 1
    fi

    case $name in
        -*|*[*?]*|*$'\n'*) member=pack.tar ;;
        *) member=$name.tar ;;
    esac

    info "reading    $name"
    run_jobs job_sums || { err "couldn't read all of '${T_PATH[cur]}', original kept"; return 1; }
    n=$(wc -l <"$WORK/sums")
    if [ "$(( n ))" -ne "${T_FILES[cur]}" ]; then
        err "files came or went in '${T_PATH[cur]}' while it was read, original kept"
        return 1
    fi
    run_jobs job_tar || { err "couldn't make the tar of '${T_PATH[cur]}', original kept"; return 1; }
    size=$(file_size "$WORK/$member")

    if [ "$mode" = max ]; then
        how=zpaq; jobs=(job_zpaq)
        # zpaq adds about a kilobyte of its own, which loses on tiny files
        if [ "$size" -lt "$MIB" ]; then
            if [ "$HAVE_XZ" -eq 1 ]; then jobs+=(job_xz); how="$how, xz"; fi
            if [ "$HAVE_BZIP3" -eq 1 ]; then jobs+=(job_bzip3); how="$how, bzip3"; fi
        fi
    else
        how=""
        if [ "$HAVE_XZ" -eq 1 ]; then jobs+=(job_xz); how=xz; fi
        if [ "$HAVE_BZIP3" -eq 1 ]; then jobs+=(job_bzip3); how="${how:+$how and }bzip3"; fi
    fi
    info "packing    $name with $how"
    run_jobs "${jobs[@]}" || { err "packing '$name' failed, original kept"; return 1; }
    keep_smallest "$WORK/a.zpaq" "$WORK/a.xz" "$WORK/a.bz3" || { err "packing '$name' made no archive, original kept"; return 1; }
    rm -f -- "$WORK/$member"
    suffix=tar.$ext

    if [ "$encrypt" -eq 1 ]; then
        info "encrypting $name"
        run_jobs job_encrypt || { err "encrypting '$name' failed, original kept"; return 1; }
        rm -f -- "$archive"
        archive=$archive.gpg
        suffix=$suffix.gpg
    fi

    size=$(file_size "$archive")
    parts=("$archive")
    if [ "$split_bytes" -gt 0 ] && [ "$size" -gt "$split_bytes" ]; then
        if [ "$(( (size + split_bytes - 1) / split_bytes ))" -gt "$MAX_PARTS" ]; then
            err "'$name' would take more than $MAX_PARTS parts of $(fmt_size "$split_bytes"), so it's left in one piece"
        else
            run_jobs job_split || { err "splitting '$name' failed, original kept"; return 1; }
            rm -f -- "$archive"
            parts=("$WORK"/part.*)
        fi
    fi

    info "checking   $name"
    run_jobs job_check || { err "the archive of '$name' doesn't unpack again, so it's thrown away and the original kept"; return 1; }
    if ! cmp -s -- "$WORK/tar.hash" "$WORK/check.hash"; then
        err "the archive of '$name' doesn't match the original, so it's thrown away and the original kept"
        return 1
    fi

    # --- Into place, never over anything ---
    base="${out%/}/$name.$suffix"; i=1
    while taken "$base"; do base="${out%/}/${name}_$i.$suffix"; i=$((i + 1)); done
    if ! place "$base"; then
        err "couldn't move the archive of '$name' into '$out', original kept"
        for p in "${PLACED[@]}"; do rm -f -- "$p"; done
        PLACED=()
        return 1
    fi

    width=$(( T_BYTES[cur] ))
    if [ "$size" -ge "$width" ]; then pct=" (no smaller than the original)"
    else pct=" ($(whole "$size * 100 / $width")% of the original)"; fi
    if [ "${#parts[@]}" -gt 1 ]; then
        info "packed     $base.001 to .$(printf '%03d' "${#parts[@]}"), $(fmt_size "$size")$pct"
    else
        info "packed     $base, $(fmt_size "$size")$pct"
    fi
    info "checked    unpacked it again, and it matches the original"
    [ "$outer" -eq 0 ] || info "wrote      $base.sha256"

    # Kept for the look at the original right before deleting it
    mv -- "$WORK/sums" "$SCRATCH/sums.$cur"
    mv -- "$WORK/layout" "$SCRATCH/layout.$cur"
    DONE+=("$cur")
    PLACED=()
    drop_work
}

# place BASE: move the parts to BASE or BASE.001 and up, then write the
# checksum. -n so a file that turned up in the meantime is left alone.
place() {
    local base=$1 p to n=0 names=()
    for p in "${parts[@]}"; do
        n=$((n + 1))
        to=$base
        [ "${#parts[@]}" -eq 1 ] || to="$base.$(printf '%03d' "$n")"
        mv -n -- "$p" "$to" || return 1
        [ ! -e "$p" ] || return 1
        PLACED+=("$to")
        names+=("${to##*/}")
    done
    [ "$outer" -eq 1 ] || return 0
    (cd -- "${base%/*}/" && sha256sum -- "${names[@]}") >"$WORK/archive.sha256" || return 1
    mv -n -- "$WORK/archive.sha256" "$base.sha256" || return 1
    [ ! -e "$WORK/archive.sha256" ] || return 1
    PLACED+=("$base.sha256")
}

# ---------------------------------------------------------------------------
# Deleting
# ---------------------------------------------------------------------------
job_recheck() {
    sums "${T_PARENT[cur]}" "${T_NAME[cur]}" >"$SCRATCH/now.sums" || return 1
    layout "${T_PARENT[cur]}" "${T_NAME[cur]}" >"$SCRATCH/now.layout" || return 1
}

delete_one() {
    local path
    cur=$1
    path=${T_PATH[cur]:?}
    if ! run_jobs job_recheck 2>/dev/null \
        || ! cmp -s -- "$SCRATCH/sums.$cur" "$SCRATCH/now.sums" \
        || ! cmp -s -- "$SCRATCH/layout.$cur" "$SCRATCH/now.layout"; then
        err "'$path' has changed since it was packed, so it's kept"
        return 1
    fi
    # A read-only folder can't be emptied, even by the one who owns it
    if [ -d "$path" ]; then
        find "$path" -type d ! -perm -u+w -exec chmod u+w {} + 2>/dev/null || true
    fi
    if ! rm -rf -- "$path"; then
        err "couldn't delete all of '$path'"
        return 1
    fi
    info "deleted    $path"
}

delete_originals() {
    local i total=0 rc=0
    [ "${#DONE[@]}" -ne 0 ] || return 0
    if [ -z "$del" ]; then
        for i in "${DONE[@]}"; do total=$(( total + T_BYTES[i] )); done
        printf '\n'
        if [ "${#DONE[@]}" -eq 1 ]; then
            del=$(ask_yn "Delete the original ${T_PATH[DONE[0]]} ($(fmt_size "$total"))? This can't be undone." 0)
        else
            info "These are packed and checked:"
            for i in "${DONE[@]}"; do info "  ${T_PATH[i]} ($(fmt_size "${T_BYTES[i]}"))"; done
            del=$(ask_yn "Delete all ${#DONE[@]} originals ($(fmt_size "$total"))? This can't be undone." 0)
        fi
    fi
    [ "$del" -eq 1 ] || return 0
    for i in "${DONE[@]}"; do delete_one "$i" || rc=1; done
    return "$rc"
}

# ---------------------------------------------------------------------------
# The settings screen, for pack with nothing to pack given
# ---------------------------------------------------------------------------
MENU_MSG=""

rule() { printf '%s\n' "------------------------------------------------------------------------"; }
menu_head() { printf ' %s%s%s\n' "$C_BLD" "$1" "$C_RST"; }
menu_item() { printf '  %s%2d%s  %-16s  %s\n' "$C_CYN" "$1" "$C_RST" "$2" "$3"; }
yes_no() { if [ "$1" -eq 1 ]; then printf yes; else printf no; fi; }

desc_targets() {
    case ${#T_PATH[@]} in
        0) printf '%s(not set)%s' "$C_RED" "$C_RST" ;;
        1) printf '%s (%s)' "${T_PATH[0]}" "$(how_big 0)" ;;
        *) printf '%s of them, %s' "${#T_PATH[@]}" "$(fmt_size "$(total_bytes)")" ;;
    esac
}

desc_mode() {
    local name bytes secs
    if [ "$mode" = max ]; then
        name="smallest (zpaq)"; bytes=$EST_MAX_BYTES; secs=$EST_MAX_SECS
        if [ "$HAVE_ZPAQ" -eq 0 ]; then printf '%s%s, not installed%s' "$C_RED" "$name" "$C_RST"; return; fi
    else
        name="fast ($(fast_tools))"; bytes=$EST_FAST_BYTES; secs=$EST_FAST_SECS
        if ! can_fast; then printf '%s%s, not installed%s' "$C_RED" "$name" "$C_RST"; return; fi
    fi
    printf '%s' "$name"
    [ "${#T_PATH[@]}" -eq 0 ] || printf ', about %s, %s' "$(fmt_size "$bytes")" "$(fmt_time "$secs")"
}

desc_threads() {
    if [ "$threads" -gt 0 ]; then printf '%s' "$threads"
    elif [ "$mode" = max ]; then printf 'every core there'\''s RAM for (%s)' "$(fit_threads "$ZPAQ_THREAD_MIB")"
    else printf 'every core there'\''s RAM for (%s)' "$(fit_threads "$XZ_THREAD_MIB")"; fi
}

desc_delete() {
    case $del in
        1) printf '%sdelete it once the archive is checked%s' "$C_YEL" "$C_RST" ;;
        0) printf 'keep it' ;;
        *) printf 'ask once the archive is checked' ;;
    esac
}

draw_menu() {
    local i encrypted=no split=no dry_text=off
    [ "$encrypt" -eq 0 ] || encrypted="yes, asks for a password when you start"
    [ "$split_bytes" -eq 0 ] || split="into parts of $(fmt_size "$split_bytes")"
    [ "$dry" -eq 0 ] || dry_text="${C_YEL}ON${C_RST}"
    printf '\e[H\e[2J'
    printf '%spack%s\n' "$C_BLD" "$C_RST"
    rule
    menu_head "What to pack"
    menu_item 1 "Files, folders" "$(desc_targets)"
    if [ "${#T_PATH[@]}" -gt 1 ]; then
        for i in "${!T_PATH[@]}"; do
            if [ "$i" -eq 5 ]; then printf '%24sand %s more\n' "" "$(( ${#T_PATH[@]} - 5 ))"; break; fi
            printf '%24s%s (%s)\n' "" "${T_PATH[i]}" "$(how_big "$i")"
        done
    fi
    menu_head "How to pack it"
    menu_item 2 "Compression"      "$(desc_mode)"
    menu_item 3 "Threads"          "$(desc_threads)"
    menu_item 4 "Encrypt"          "$encrypted"
    menu_item 5 "Split"            "$split"
    menu_head "Checksums"
    menu_item 6 "Of the files"     "$(yes_no "$inner")$([ "$inner" -eq 0 ] || printf ', inside the archive')"
    menu_item 7 "Of the archive"   "$(yes_no "$outer")$([ "$outer" -eq 0 ] || printf ', in a .sha256 file next to it')"
    menu_head "Where things go"
    menu_item 8 "Archive"          "${outdir:-next to the original}"
    menu_item 9 "Original"         "$(desc_delete)"
    menu_head "Other"
    menu_item 10 "Tool output"     "$(if [ "$verbose" -eq 1 ]; then printf shown; else printf 'hidden, unless something fails'; fi)"
    rule
    printf '  %sEnter%s start   %s1-10%s change   %sn%s dry run: %s   %sq%s quit\n' \
        "$C_BLD" "$C_RST" "$C_BLD" "$C_RST" "$C_BLD" "$C_RST" "$dry_text" "$C_BLD" "$C_RST"
    if [ -n "$MENU_MSG" ]; then printf '\n%s\n' "$MENU_MSG"; MENU_MSG=""; fi
}

# A path the way it gets typed, or dropped onto the terminal, which puts
# quotes or backslashes around spaces
typed_path() {
    local p=$1
    if [ ! -e "$p" ] && [ ! -L "$p" ]; then
        # shellcheck disable=SC2088  # a tilde that was typed
        case $p in
            \'*\') p=${p#\'}; p=${p%\'}; p=${p//"'\\''"/"'"} ;;
            \"*\") p=${p#\"}; p=${p%\"} ;;
            "~"|"~/"*) p=$HOME${p#"~"} ;;
        esac
    fi
    if [ ! -e "$p" ] && [ ! -L "$p" ]; then
        case $p in *\\*) if [ -e "${p//\\/}" ]; then p=${p//\\/}; fi ;; esac
    fi
    printf '%s' "$p"
}

# What the last check complained about, as a list
complaints() { sed 's/^pack: //; s/^/  - /' "$SCRATCH/complaints"; }

edit_targets() {
    local v i prompt
    while true; do
        printf '\n'
        prompt="  File or folder to pack: "
        if [ "${#T_PATH[@]}" -ne 0 ]; then
            for i in "${!T_PATH[@]}"; do
                printf '  %s%2d%s  %s (%s)\n' "$C_CYN" "$((i + 1))" "$C_RST" "${T_PATH[i]}" "$(how_big "$i")"
            done
            prompt="  Another one, a number to take it off, or Enter when done: "
        fi
        read -e -r -p "$prompt" v || return 0
        [ -n "$v" ] || return 0
        # ${#v} keeps a long row of digits out of the arithmetic
        if [[ $v =~ ^[0-9]+$ ]] && [ "${#v}" -le 4 ] && [ "$((10#$v))" -ge 1 ] && [ "$((10#$v))" -le "${#T_PATH[@]}" ]; then
            drop_target "$((10#$v - 1))"
        elif ! add_target "$(typed_path "$v")" 2>"$SCRATCH/complaints"; then
            complaints
        fi
    done
}

edit_mode() {
    show_estimates
    ask_mode || true
}

edit_threads() {
    local v cur=""
    [ "$threads" -eq 0 ] || cur=$threads
    while true; do
        read -e -r -p "  Threads (empty for every core there's RAM for): " -i "$cur" v || return 0
        if [ -z "$v" ]; then threads=0; return; fi
        if valid_threads "$v"; then threads=$((10#$v)); return; fi
        printf '  Please enter a whole number of 1 or more.\n'
    done
}

edit_encrypt() {
    if [ "$encrypt" -eq 1 ]; then encrypt=0
    elif have gpg; then encrypt=1; MENU_MSG="A lost password means a lost archive."
    else MENU_MSG="Encrypting needs gpg, and it isn't installed."; fi
}

edit_split() {
    local v n
    if ! have split; then MENU_MSG="Splitting needs the split command, and it isn't installed."; return; fi
    while true; do
        read -e -r -p "  Size of a part, like 700MB or 4G (empty for no splitting): " -i "$split_text" v || return 0
        if [ -z "$v" ]; then split_bytes=0; split_text=""; return; fi
        if n=$(parse_size "$v"); then split_bytes=$n; split_text=$v; return; fi
        printf '  Please enter a size like 700MB, 4G or 4. A plain number is GiB.\n'
    done
}

edit_outdir() {
    local v p parent
    while true; do
        read -e -r -p "  Folder for the archive (empty for next to the original): " -i "$outdir" v || return 0
        if [ -z "$v" ]; then outdir=""; return; fi
        v=$(typed_path "$v")
        if [ -d "$v" ]; then
            v=$(cd -- "$v" && pwd -P) || continue
        elif [ -e "$v" ] || [ -L "$v" ]; then
            printf "  '%s' isn't a folder.\n" "$v"; continue
        else
            parent=$(cd -- "$(dirname -- "$v")" 2>/dev/null && pwd -P) \
                || { printf "  The folder '%s' would go in doesn't exist.\n" "$v"; continue; }
            v="${parent%/}/$(basename -- "$v")"
        fi
        # Before creating anything, since that would change what gets packed
        for p in "${T_PATH[@]}"; do
            case "$v/" in "$p"/*) MENU_MSG="The archive of '$p' can't go inside it."; return ;; esac
        done
        if [ ! -d "$v" ]; then
            [ "$(ask_yn "  '$v' doesn't exist. Create it?" 0)" -eq 1 ] || continue
            mkdir -- "$v" || continue
        fi
        outdir=$v
        return
    done
}

edit_delete() {
    local a d=1
    case $del in 1) d=2 ;; 0) d=3 ;; esac
    printf '\n  1  ask once the archive is checked\n  2  delete it once the archive is checked, without asking\n  3  keep it\n\n'
    a=$(ask "What about the original? [$d]: ")
    case ${a:-$d} in
        1) del="" ;;
        2) del=1 ;;
        3) del=0 ;;
        *) MENU_MSG="Unknown choice '$a', nothing changed." ;;
    esac
}

edit_item() {
    case $1 in
        1)  edit_targets ;;
        2)  edit_mode ;;
        3)  edit_threads ;;
        4)  edit_encrypt ;;
        5)  edit_split ;;
        6)  inner=$((1 - inner)) ;;
        7)  outer=$((1 - outer)) ;;
        8)  edit_outdir ;;
        9)  edit_delete ;;
        10) verbose=$((1 - verbose)) ;;
        *)  MENU_MSG="Unknown choice '$1'." ;;
    esac
}

# Puts every reason not to start in MENU_MSG. The screen can stay open for
# hours, so everything gets a fresh look first.
can_start() {
    local p paths=("${T_PATH[@]}") why=""
    T_PATH=(); T_PARENT=(); T_NAME=(); T_FILES=(); T_BYTES=(); T_ENTRIES=(); T_LIST=()
    if [ "${#paths[@]}" -eq 0 ]; then why+=$'\n'"  - there's nothing to pack yet, type 1 to pick something"; fi
    for p in "${paths[@]}"; do
        add_target "$p" 2>"$SCRATCH/complaints" || why+=$'\n'"$(complaints), so it's off the list"
    done
    if [ "$mode" = max ] && [ "$HAVE_ZPAQ" -eq 0 ]; then
        why+=$'\n'"  - smallest needs zpaq: $(install_hint zpaq). Or type 2 and pick fast."
    elif [ "$mode" = fast ] && ! can_fast; then
        why+=$'\n'"  - fast needs xz or bzip3: $(install_hint 'xz bzip3'). Or type 2 and pick smallest."
    fi
    [ -n "$why" ] || return 0
    MENU_MSG="${C_RED}Can't start yet:${C_RST}$why"
    return 1
}

run_menu() {
    local choice was=""
    # Everything needs an answer here, since the screen shows them all
    if [ -z "$mode" ]; then
        mode=max
        if [ "$HAVE_ZPAQ" -eq 0 ] && can_fast; then mode=fast; fi
    fi
    inner=${inner:-1}; outer=${outer:-1}
    if [ "$assume_yes" -eq 1 ]; then del=${del:-0}; fi
    while true; do
        if [ "${#T_PATH[@]}" -ne 0 ]; then
            printf 'Working out sizes and times...\n'
            work_out_estimates
            # Once per set of files, not under every screen
            if [ "$EST_FOR" != "$was" ] && [ -z "$MENU_MSG" ] && hardly_shrinks; then MENU_MSG=$HARDLY_SHRINKS; fi
            was=$EST_FOR
        fi
        draw_menu
        read -r -p "> " choice || { printf '\n'; exit 0; }
        case ${choice,,} in
            "") can_start || continue
                if [ "$del" = 1 ] && [ "$dry" -eq 0 ]; then
                    [ "$(ask_yn "Delete the original without asking, once the archive is checked? This can't be undone." 0)" -eq 1 ] || continue
                fi
                printf '\n'
                return 0 ;;
            n)  dry=$((1 - dry)) ;;
            q)  exit 0 ;;
            *)  if [[ $choice =~ ^[0-9]{1,4}$ ]]; then edit_item "$((10#$choice))"
                else MENU_MSG="Unknown choice '$choice'."; fi ;;
        esac
    done
}

# ---------------------------------------------------------------------------
parse_args() {
    local opt
    while getopts ':mfiIaADkes:o:t:ynvh-:' opt; do
        case $opt in
            m) mode=max ;;     f) mode=fast ;;
            i) inner=1 ;;      I) inner=0 ;;
            a) outer=1 ;;      A) outer=0 ;;
            D) del=1 ;;        k) del=0 ;;
            e) encrypt=1 ;;
            s) split_bytes=$(parse_size "$OPTARG") || usage_error "-s needs a size like 700MB, 4G or 4"
               split_text=$OPTARG ;;
            o) outdir=$(cd -- "$OPTARG" 2>/dev/null && pwd -P) || usage_error "-o: '$OPTARG' isn't a folder" ;;
            t) valid_threads "$OPTARG" || usage_error "-t needs a whole number of 1 or more"
               threads=$((10#$OPTARG)) ;;
            y) assume_yes=1 ;;
            n) dry=1 ;;
            v) verbose=1 ;;
            h) usage; exit 0 ;;
            -) case $OPTARG in
                   help) usage; exit 0 ;;
                   *) usage_error "unknown option --$OPTARG (see pack -h)" ;;
               esac ;;
            :) usage_error "option -$OPTARG needs a value (see pack -h)" ;;
            *) usage_error "unknown option -$OPTARG (see pack -h)" ;;
        esac
    done
    TARGETS=("${@:OPTIND}")
    # The settings screen needs a terminal on both ends
    if [ "${#TARGETS[@]}" -eq 0 ] && ! { [ -t 0 ] && [ -t 1 ]; }; then usage >&2; exit 2; fi
}

TARGETS=()

main() {
    local t i rc=0
    parse_args "$@"
    find_tools
    SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/pack.XXXXXX")

    [ "${#TARGETS[@]}" -ne 0 ] || run_menu

    # All of them before any work, so a typo in the last one shows up now and
    # not in an hour. The screen has already done this for what was picked there.
    for t in "${TARGETS[@]}"; do
        add_target "$t" || rc=1
    done
    [ "$rc" -eq 0 ] || { err "nothing was packed"; exit 1; }

    for i in "${!T_PATH[@]}"; do describe "$i"; done
    if [ "$dry" -eq 1 ]; then
        show_estimates
        info "Dry run, nothing was packed."
        return 0
    fi
    ask_everything
    printf '\n'

    for i in "${!T_PATH[@]}"; do
        pack_one "$i" || { rc=1; drop_work; }
    done
    delete_originals || rc=1
    return "$rc"
}

main "$@"
