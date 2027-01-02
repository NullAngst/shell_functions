#!/usr/bin/env bash
#
# pack - squeeze a file or folder into the smallest archive it can, check the
# archive by unpacking it again, and only then offer to delete the original.
# unpack opens everything this makes.
#
# Usage: pack [options] <file|directory> [more...]    (pack -h for the options)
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

HAVE_ZPAQ=0; HAVE_XZ=0; HAVE_BZIP3=0

usage() {
    cat <<'EOF'
Usage: pack [options] <file|directory> [more...]

Packs each target into an archive next to it, checks the archive by unpacking
it again, then asks if you want the original deleted. It asks about anything
you don't set with a flag.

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
    local arg=$1 path parent name p n=${#T_PATH[@]} list home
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
    list="$SCRATCH/list.$n"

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

    T_PATH+=("$path"); T_PARENT+=("$parent"); T_NAME+=("$name")
    T_BYTES+=("$(LC_ALL=C awk '/^ *[0-9]+ \// { s += $1 } END { printf "%.0f", s }' "$list")")
    T_FILES+=("$(count_entries "$path" -type f)")
    T_ENTRIES+=("$(count_entries "$path")")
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

describe() {
    local i=$1 files=""
    if [ -d "${T_PATH[i]}" ]; then files="${T_FILES[i]} files, "; fi
    info "${T_NAME[i]}: $files$(fmt_size "${T_BYTES[i]}")"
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
    local i=$1 out=$2 list="$SCRATCH/list.$1" off len f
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
        t_xz=$(timed sh -c 'xz -9e -c <"$1" >"$1.xz"' sh "$s")
        n=$(file_size "$s.xz"); [ "$n" -ge "$best" ] || best=$n
    fi
    if [ "$HAVE_BZIP3" -eq 1 ]; then
        t_bz=$(timed sh -c 'bzip3 -e -b 8 -c <"$1" >"$1.bz3"' sh "$s")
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

show_estimates() {
    local i total=0 fast_tools="xz or bzip3"
    for i in "${!T_PATH[@]}"; do
        estimate "$i"
        total=$(( total + T_BYTES[i] ))
    done
    [ "$HAVE_XZ" -eq 1 ] || fast_tools="bzip3"
    [ "$HAVE_BZIP3" -eq 1 ] || fast_tools="xz"
    printf '\n'
    if [ "$HAVE_ZPAQ" -eq 1 ]; then
        printf '  1  smallest   %-12s about %-10s  %-15s slow to unpack too\n' \
            zpaq "$(fmt_size "$EST_MAX_BYTES")" "$(fmt_time "$EST_MAX_SECS")"
    else
        printf '  1  smallest   zpaq         not installed: %s\n' "$(install_hint zpaq)"
    fi
    if can_fast; then
        printf '  2  fast       %-12s about %-10s  %s\n' \
            "$fast_tools" "$(fmt_size "$EST_FAST_BYTES")" "$(fmt_time "$EST_FAST_SECS")"
    else
        printf '  2  fast       not installed: %s\n' "$(install_hint 'xz bzip3')"
    fi
    printf '\n'
    if [ "$total" -gt "$MIB" ] && [ "$EST_FAST_BYTES" -gt "$(whole "$total * 0.95")" ]; then
        info "This is mostly compressed already, so don't expect it to shrink much."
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

ask_mode() {
    local a d=1
    if [ "$HAVE_ZPAQ" -eq 0 ] && ! can_fast; then need_fast; fi
    [ "$HAVE_ZPAQ" -eq 1 ] || d=2
    while true; do
        a=$(ask "Which one? [$d]: ")
        case ${a:-$d} in
            1) [ "$HAVE_ZPAQ" -eq 1 ] && { mode=max; return; }
               printf '  zpaq isn'\''t installed.\n' >&2 ;;
            2) can_fast && { mode=fast; return; }
               printf '  Neither xz nor bzip3 is installed.\n' >&2 ;;
            q|Q) exit 1 ;;
            *) printf '  Please enter 1 or 2, or q to quit.\n' >&2 ;;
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
        *)    show_estimates; ask_mode ;;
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
parse_args() {
    local opt
    while getopts ':mfiIaADkes:o:t:ynvh-:' opt; do
        case $opt in
            m) mode=max ;;     f) mode=fast ;;
            i) inner=1 ;;      I) inner=0 ;;
            a) outer=1 ;;      A) outer=0 ;;
            D) del=1 ;;        k) del=0 ;;
            e) encrypt=1 ;;
            s) split_bytes=$(parse_size "$OPTARG") || usage_error "-s needs a size like 700MB, 4G or 4" ;;
            o) outdir=$(cd -- "$OPTARG" 2>/dev/null && pwd -P) || usage_error "-o: '$OPTARG' isn't a folder" ;;
            t) [[ $OPTARG =~ ^0*[1-9][0-9]{0,3}$ ]] || usage_error "-t needs a whole number of 1 or more"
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
    if [ "${#TARGETS[@]}" -eq 0 ]; then usage >&2; exit 2; fi
}

TARGETS=()

main() {
    local t i rc=0
    parse_args "$@"
    find_tools
    SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/pack.XXXXXX")

    # All of them before any work, so a typo in the last one shows up now and
    # not in an hour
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
