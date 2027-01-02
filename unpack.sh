#!/usr/bin/env bash
#
# unpack - recursively extract archives into a directory of their own, then
# delete the source archive (and its sibling volumes) on success.
#
# Formats: tar, tar.gz/tgz, tar.bz2/tbz2/tbz, tar.xz/txz, tar.zst/tzst,
# tar.bz3, tar.zpaq, zip, rar, 7z, bare gz/bz2/xz/zst/bz3, and multi-volume
# sets (.partN.rar, .rNN/.sNN, .zNN, .zip.NNN, .7z.NNN, and generic .NNN
# splits such as name.tar.001). Also what pack encrypts: tar.zpaq.gpg,
# tar.xz.gpg and tar.bz3.gpg.
#
# Usage: unpack [-k] [-n] [-v] [-r] [-d N] <file|directory> [more...]
#   -k   keep source archives instead of deleting them
#   -n   dry run: report what would happen, change nothing
#   -v   verbose: show extractor output
#   -r   for a directory target, also look in its subdirectories
#   -d N maximum nesting depth for archives inside archives (default 8)
#   -h   this help
#
# Everything an archive extracts is searched in full, subfolders included,
# for archives inside it. A directory given on the command line is only
# searched at its top level unless -r is given.
#
# An archive that holds just one file or folder with the archive's own name
# comes out as that, without another folder around it.
#
# Checksums from pack are checked without asking: NAME.sha256 next to the
# archive before it's opened, and NAME.sha256 inside it before anything that
# came out is touched. If one doesn't match, the archive stays.
#
# Exit status: 0 if every target succeeded, 1 otherwise, 2 on usage errors.
#
# External tools are only required for the formats actually encountered:
# tar, gzip, bzip2, xz, zstd, bzip3, zpaq, gpg, unrar (or 7z), and 7z/7zz/7za.
# sha256sum is only needed for checksums. find is always needed.

# Strict mode and exit would leak into the calling shell, so refuse to be sourced.
(return 0 2>/dev/null) && { printf 'unpack: run this as a command, do not source it\n' >&2; return 1; }

set -euo pipefail
# An exported CDPATH can send cd to a different folder of the same name
unset CDPATH

# Temp folders next to the archives, for parts being joined and the like
_unpack_stages=()
# shellcheck disable=SC2317,SC2329  # called by the EXIT trap
_unpack_cleanup() {
    local p
    for p in "${_unpack_stages[@]}"; do rm -rf -- "$p"; done
}
trap _unpack_cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# RAM one zpaq thread takes at its highest level, in MiB
readonly _unpack_zpaq_mib=900

# Set from the command line in main()
_unpack_keep=0
_unpack_dry=0
_unpack_verbose=0
_unpack_maxdepth=8
_unpack_recurse=0

_unpack_usage() {
    cat <<'EOF'
Usage: unpack [-k] [-n] [-v] [-r] [-d N] <file|directory> [more...]
  -k   keep source archives instead of deleting them
  -n   dry run: report what would happen, change nothing
  -v   verbose: show extractor output
  -r   for a directory target, also look in its subdirectories
  -d N maximum nesting depth for archives inside archives (default 8)
  -h   show this help
EOF
}

_unpack_warn() { printf 'unpack: %s\n' "$*" >&2; }
_unpack_info() { printf '%s\n' "$*"; }
_unpack_have() { command -v "$1" >/dev/null 2>&1; }

# Run an extractor with stdin closed (so it can never block on a password
# prompt) and stdout suppressed unless -v was given. stderr always passes
# through so real failures stay visible.
_unpack_run() {
    if [ "${_unpack_verbose:-0}" -eq 1 ]; then
        "$@" < /dev/null
    else
        "$@" < /dev/null > /dev/null
    fi
}

# The same for a tar at the end of a pipe
_unpack_run_in() {
    if [ "${_unpack_verbose:-0}" -eq 1 ]; then "$@"; else "$@" > /dev/null; fi
}
_unpack_tv=""

# First available 7-Zip binary. 7za cannot read rar, which is handled below.
_unpack_7zbin() {
    local b=""
    for b in 7zz 7z 7za; do
        if _unpack_have "$b"; then
            printf '%s' "$b"
            return 0
        fi
    done
    return 1
}

# Classify a lowercased basename. Order matters: longer suffixes first.
_unpack_kind() {
    case "$1" in
        *.tar.gz|*.tgz)          printf 'tar_gz' ;;
        *.tar.bz2|*.tbz2|*.tbz)  printf 'tar_bz2' ;;
        *.tar.xz|*.txz)          printf 'tar_xz' ;;
        *.tar.zst|*.tzst)        printf 'tar_zst' ;;
        *.tar.bz3)               printf 'tar_bz3' ;;
        *.tar.zpaq)              printf 'tar_zpaq' ;;
        # Only the names pack makes. Other .gpg files can be pw_manager vaults
        # or folder_encrypt's, and those aren't for this to open and delete.
        *.tar.zpaq.gpg|*.tar.xz.gpg|*.tar.bz3.gpg) printf 'gpg' ;;
        *.tar)                   printf 'tar' ;;
        *.rar)                   printf 'rar' ;;
        *.zip|*.zip.001)         printf 'zip' ;;
        *.7z|*.7z.001)           printf '7z' ;;
        *.gz)                    printf 'gz' ;;
        *.bz2)                   printf 'bz2' ;;
        *.xz)                    printf 'xz' ;;
        *.zst)                   printf 'zst' ;;
        *.bz3)                   printf 'bz3' ;;
        *.[0-9][0-9][0-9])       printf 'split' ;;
        *) return 1 ;;
    esac
}

# True for a non-first volume of a multi-volume set. Those are pulled in by
# the extractor when the first volume is opened, so they are never a target.
_unpack_is_continuation() {
    local lb="$1"
    case "$lb" in
        *.part[0-9]*.rar)
            case "$lb" in
                *.part1.rar|*.part01.rar|*.part001.rar|*.part0001.rar) return 1 ;;
                *) return 0 ;;
            esac
            ;;
    esac
    if [[ $lb =~ \.[rs][0-9][0-9]$ ]] || [[ $lb =~ \.z[0-9][0-9]+$ ]]; then
        return 0
    fi
    if [[ $lb =~ \.[0-9][0-9][0-9]$ ]] && [[ ! $lb =~ \.001$ ]]; then
        return 0
    fi
    return 1
}

# Remove one known archive suffix from a basename, preserving its case.
_unpack_strip_suffix() {
    local b="$1"
    local lb="${b,,}"

    case "$lb" in
        *.part[0-9]*.rar)
            local t="${b%.*}"
            printf '%s' "${t%.*}"
            return ;;
    esac

    local suf=""
    for suf in .tar.zpaq.gpg .tar.xz.gpg .tar.bz3.gpg \
               .tar.gz .tar.bz2 .tar.xz .tar.zst .tar.bz3 .tar.zpaq \
               .tgz .tbz2 .tbz .txz .tzst \
               .tar .zip.001 .zip .7z.001 .7z .rar .gz .bz2 .xz .zst .bz3; do
        case "$lb" in
            *"$suf")
                printf '%s' "${b:0:$(( ${#b} - ${#suf} ))}"
                return ;;
        esac
    done

    case "$lb" in
        *.[0-9][0-9][0-9])
            printf '%s' "${b:0:$(( ${#b} - 4 ))}"
            return ;;
    esac

    printf '%s' "$b"
}

# A path that does not exist yet, so extraction never merges into or
# overwrites something that was already there. A symlink that leads nowhere
# counts as there: -e says no to it, but writing to it creates the file it
# points at. An archive can hold a link called "x" and a file "x.gz", and
# decompressing that one would have written outside the folder.
_unpack_unique_path() {
    local p="$1"
    local i=1
    if [ ! -e "$p" ] && [ ! -L "$p" ]; then
        printf '%s' "$p"
        return
    fi
    while [ -e "${p}_$i" ] || [ -L "${p}_$i" ]; do
        i=$((i + 1))
    done
    printf '%s' "${p}_$i"
}

# Delete the volumes belonging to one archive set. The prefix is compared
# literally rather than being spliced into a glob, so a name containing *, ?
# or [ ] cannot reach unrelated files. The prefix must match exactly, so
# unpacking Foo.zip never takes foo.zip with it. Only the volume suffix
# (.R01 vs .r01) is compared without regard to case.
_unpack_delete_set() {
    local dir="$1" prefix="$2" mode="$3"
    local plen="${#prefix}"
    local f="" b="" suf=""

    while IFS= read -r -d '' f; do
        b="${f##*/}"
        [ "${b:0:$plen}" = "$prefix" ] || continue
        suf="${b:$plen}"
        suf="${suf,,}"
        case "$mode" in
            rar_old)  [[ $suf =~ ^\.(rar|r[0-9][0-9]|s[0-9][0-9])$ ]] || continue ;;
            rar_part) [[ $suf =~ ^\.part[0-9]+\.rar$ ]] || continue ;;
            zip)      [[ $suf =~ ^(\.zip|\.z[0-9][0-9]+|\.zip\.[0-9][0-9][0-9])$ ]] || continue ;;
            sevenz)   [[ $suf =~ ^(\.7z|\.7z\.[0-9][0-9][0-9])$ ]] || continue ;;
            split)    [[ $suf =~ ^\.[0-9][0-9][0-9]$ ]] || continue ;;
            *) continue ;;
        esac
        rm -f -- "$f"
    done < <(find "$dir" -mindepth 1 -maxdepth 1 -type f -print0)
}

_unpack_missing() {
    _unpack_warn "cannot extract '$2': $1 is not installed"
    return 1
}

# Makes a temp folder in $1 that the cleanup knows about, and puts its name in
# _unpack_stage. Next to the archive, since /tmp is often kept in RAM.
_unpack_stage=""
_unpack_new_stage() {
    _unpack_stage=$(mktemp -d "${1%/}/.unpack.XXXXXX") || return 1
    _unpack_stages+=("$_unpack_stage")
}

# "HASH  NAME" for every file in folder or file $2, which is in folder $1,
# the same way pack writes them. Only real files are read, so a symlink or a
# pipe in the archive can't send it anywhere else.
_unpack_sums() {
    local n="$2"
    case "$n" in -*) n="./$n" ;; esac
    (
        cd -- "$1" || exit 1
        find "$n" -type f -exec sha256sum {} + | LC_ALL=C sort -k 2
    )
}

# Check NAME.sha256 next to an archive. $1 folder, $2 name of the archive
# without .001, $3 1 when it's in parts. Lines about other files mean someone
# else wrote it, and those are left alone.
_unpack_check_outer() {
    local dir="$1" name="$2" split="$3" list="$1/$2.sha256"
    local line="" file="" got="" bad=0 seen=0
    [ -f "$list" ] && [ ! -L "$list" ] || return 0
    if ! _unpack_have sha256sum; then
        _unpack_warn "sha256sum is not installed, so '$name.sha256' can't be checked"
        return 0
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line/ \*/  }"
        file="${line#*  }"
        case "$split$file" in
            "0$name"|"1$name".[0-9][0-9][0-9]) ;;
            *) continue ;;
        esac
        seen=$((seen + 1))
        if [ ! -f "$dir/$file" ]; then
            _unpack_warn "'$file' is missing"
            bad=1
            continue
        fi
        got=$(cd -- "$dir" && sha256sum -- "$file") || got=""
        if [ "$got" != "$line" ]; then
            _unpack_warn "'$file' is damaged, it doesn't match '$name.sha256'"
            bad=1
        fi
    done < "$list"
    [ "$seen" -gt 0 ] || return 0
    _unpack_outer_list="$list"
    [ "$bad" -eq 0 ] || return 1
    _unpack_info "checked '$name': matches its checksum"
}
_unpack_outer_list=""

# Check every NAME.sha256 that came out right next to a NAME, in folder $1
_unpack_check_inner() {
    local dest="$1" list="" name="" line="" bad="" good="" rc=0 foreign=0 want=""
    while IFS= read -r -d '' list; do
        name="${list##*/}"
        name="${name%.sha256}"
        if [ -z "$name" ] || [ -L "$dest/$name" ]; then continue; fi
        [ -d "$dest/$name" ] || [ -f "$dest/$name" ] || continue
        # Only a list like pack's: a hash and a path in NAME on every line
        foreign=0
        want="$name"
        case "$name" in -*) want="./$name" ;; esac
        while IFS= read -r line || [ -n "$line" ]; do
            [[ $line =~ ^\\?[0-9a-f]{64}\ [\ *] ]] || { foreign=1; break; }
            line="${line#\\}"
            case "${line:66}" in "$want"|"$want"/*) ;; *) foreign=1; break ;; esac
        done < "$list"
        [ "$foreign" -eq 0 ] || continue
        if ! _unpack_have sha256sum; then
            _unpack_warn "sha256sum is not installed, so '$name.sha256' can't be checked"
            continue
        fi
        # Lines in the list that the files here don't make
        bad=$(_unpack_sums "$dest" "$name" \
            | LC_ALL=C awk '{ sub(/ \*/, "  ") } !list { here[$0]; next } !($0 in here)' list=0 - list=1 "$list") || {
            _unpack_warn "couldn't check the files in '$name'"
            rc=1
            continue
        }
        if [ -n "$bad" ]; then
            _unpack_warn "these don't match '$name.sha256':"
            printf '%s\n' "$bad" | sed 's/^\\//; s/^.\{66\}/  /' | sed -n 1,20p >&2
            [ "$(printf '%s\n' "$bad" | wc -l)" -le 20 ] || _unpack_warn "and more"
            rc=1
        else
            good=$(wc -l < "$list")
            _unpack_info "checked '$name': all $((good)) file(s) match"
        fi
    done < <(find "$dest" -mindepth 1 -maxdepth 1 -type f -name '*.sha256' -print0)
    return "$rc"
}

# Moving a folder to another parent needs write permission on the folder
# itself, so a read-only one gets it for the length of the move
_unpack_move() {
    if [ -d "$1" ] && [ ! -w "$1" ]; then
        chmod u+w -- "$1" && mv -- "$1" "$2" && chmod u-w -- "$2"
    else
        mv -- "$1" "$2"
    fi
}

# When all that's in $1 is one file or folder with the archive's own name
# ($3), maybe with its .sha256, move it up into $2 and remove the folder
# around it. Sets _unpack_final to what there is now. An archive that pack
# called docs_1, since docs was taken, holds docs, so a _N at the end counts
# as the same name.
_unpack_final=""
_unpack_lifted=""
_unpack_lift() {
    local dest="$1" dir="$2" stem="$3"
    local f="" name="" to="" i=1
    local -a top=()
    _unpack_final="$dest"
    _unpack_lifted=""
    while IFS= read -r -d '' f; do
        top+=("${f##*/}")
        [ "${#top[@]}" -le 2 ] || return 0
    done < <(find "$dest" -mindepth 1 -maxdepth 1 -print0)
    for f in "${top[@]}"; do
        if [ "$f" = "$stem" ]; then name="$f"; fi
    done
    if [ -z "$name" ] && [[ $stem =~ ^(.+)_[0-9]+$ ]]; then
        for f in "${top[@]}"; do
            if [ "$f" = "${BASH_REMATCH[1]}" ]; then name="$f"; fi
        done
    fi
    [ -n "$name" ] || return 0
    [ ! -L "$dest/$name" ] || return 0
    [ -d "$dest/$name" ] || [ -f "$dest/$name" ] || return 0
    local sums=0
    if [ "${#top[@]}" -eq 2 ]; then
        [ -f "$dest/$name.sha256" ] && [ ! -L "$dest/$name.sha256" ] || return 0
        sums=1
    fi

    # Out of the way first, since the folder around it has the name it needs
    _unpack_new_stage "$dir" || return 1
    local stage="$_unpack_stage"
    _unpack_move "$dest/$name" "$stage/new" || return 1
    [ "$sums" -eq 0 ] || mv -- "$dest/$name.sha256" "$stage/sums" || return 1
    rmdir -- "$dest" || return 1

    to="$dir/$name"
    while [ -e "$to" ] || [ -L "$to" ] \
        || { [ "$sums" -eq 1 ] && { [ -e "$to.sha256" ] || [ -L "$to.sha256" ]; }; }; do
        to="$dir/${name}_$i"
        i=$((i + 1))
    done
    _unpack_move "$stage/new" "$to" || { _unpack_warn "couldn't move '$name' into '$dir'"; return 1; }
    _unpack_final="$to"
    _unpack_lifted=1
    if [ "$sums" -eq 1 ]; then
        # The paths in it start with the name, so a new name needs a new list.
        # The files were checked against the old one just now.
        if [ "${to##*/}" != "$name" ] && [ "$_unpack_sums_ok" -eq 1 ]; then
            _unpack_sums "$dir" "${to##*/}" > "$stage/sums" || return 1
        fi
        mv -- "$stage/sums" "$to.sha256" || return 1
    fi
    rm -rf -- "$stage"
}
_unpack_sums_ok=0

# zpaq files can hold names with ../ in them, and zpaq follows those right out
# of the folder it's told to use. pack only ever puts one tar in there, so
# anything else is refused. $1 file, $2 destination, $3 folder for a temp.
_unpack_zpaq() {
    local file="$1" dest="$2" stage="" n=0 ram="" f=""
    local -a tars=()
    _unpack_new_stage "$3" || return 1
    stage="$_unpack_stage"
    # By a plain name, since zpaq reads * and ? in names as patterns
    ln -s -- "$(cd -- "$(dirname -- "$file")" && pwd -P)/$(basename -- "$file")" "$stage/a.zpaq" || return 1
    if ! zpaq l "$stage/a.zpaq" > "$stage/list" 2>/dev/null < /dev/null; then
        _unpack_warn "'$file' is not a zpaq archive, or it's damaged"
        rm -rf -- "$stage"
        return 1
    fi
    if grep -F '../' "$stage/list" > /dev/null; then
        _unpack_warn "'$file' tries to write outside its folder, so it's refused"
        rm -rf -- "$stage"
        return 1
    fi
    n=$(nproc 2>/dev/null) || n=1
    ram=$(awk '/^MemAvailable:/ { print int($2 / 1024); exit }' /proc/meminfo 2>/dev/null) || ram=""
    if [ -n "$ram" ] && [ "$((ram / _unpack_zpaq_mib))" -lt "$n" ]; then n=$((ram / _unpack_zpaq_mib)); fi
    [ "$n" -ge 1 ] || n=1
    mkdir -- "$stage/out" || return 1
    if ! (cd -- "$stage" && zpaq x a.zpaq -to out -t"$n" > log 2>&1 < /dev/null); then
        tail -n 3 "$stage/log" >&2
        rm -rf -- "$stage"
        return 1
    fi
    while IFS= read -r -d '' f; do tars+=("$f"); done < <(find "$stage/out" ! -type d -print0)
    if [ "${#tars[@]}" -ne 1 ] || [ "${tars[0]%.tar}" = "${tars[0]}" ]; then
        _unpack_warn "'$file' doesn't hold a single tar, so pack didn't make it. Use zpaq x for this one."
        rm -rf -- "$stage"
        return 1
    fi
    _unpack_run tar "-xp${_unpack_tv}f" "${tars[0]}" -C "$dest" || { rm -rf -- "$stage"; return 1; }
    rm -rf -- "$stage"
}

# Join the parts of $1/$2 into $3. Says which one is missing when there's a
# gap in the numbers.
_unpack_join() {
    local dir="$1" name="$2" out="$3" n=1 part="" f="" last=0
    while IFS= read -r -d '' f; do
        f="${f##*.}"
        [ "$((10#$f))" -le "$last" ] || last=$((10#$f))
    done < <(find "$dir" -mindepth 1 -maxdepth 1 -type f -name '*.[0-9][0-9][0-9]' -print0 \
        | while IFS= read -r -d '' f; do
            f="${f##*/}"
            [ "${f%.*}" != "$name" ] || printf '%s\0' "$f"
        done)
    : > "$out" || return 1
    while [ "$n" -le "$last" ]; do
        part="$name.$(printf '%03d' "$n")"
        if [ ! -f "$dir/$part" ]; then
            _unpack_warn "'$part' is missing"
            return 1
        fi
        cat -- "$dir/$part" >> "$out" || return 1
        n=$((n + 1))
    done
}

# $1 archive, $2 destination directory, $3 kind, $4 stem (for bare
# compressors, the name to write inside the destination).
_unpack_extract() {
    local file="$1" dest="$2" kind="$3" stem="$4"
    local tv=""
    if [ "$_unpack_verbose" -eq 1 ]; then tv="v"; fi
    _unpack_tv="$tv"
    local z=""

    case "$kind" in
        tar|tar_gz|tar_bz2|tar_xz|tar_zst|tar_bz3|tar_zpaq)
            _unpack_have tar || { _unpack_missing tar "$file"; return 1; }
            case "$kind" in
                tar)     _unpack_run tar "-x${tv}f" "$file" -C "$dest" ;;
                tar_gz)  _unpack_have gzip  || { _unpack_missing gzip "$file"; return 1; }
                         _unpack_run tar "-x${tv}zf" "$file" -C "$dest" ;;
                tar_bz2) _unpack_have bzip2 || { _unpack_missing bzip2 "$file"; return 1; }
                         _unpack_run tar "-x${tv}jf" "$file" -C "$dest" ;;
                tar_xz)  _unpack_have xz    || { _unpack_missing xz "$file"; return 1; }
                         # -p, since pack uses this too, and permissions have
                         # to come out the way they went in
                         _unpack_run tar "-xp${tv}Jf" "$file" -C "$dest" ;;
                tar_bz3) _unpack_have bzip3 || { _unpack_missing bzip3 "$file"; return 1; }
                         bzip3 -d -c "$file" < /dev/null | _unpack_run_in tar "-xp${tv}f" - -C "$dest" ;;
                tar_zpaq) _unpack_have zpaq || { _unpack_missing zpaq "$file"; return 1; }
                         _unpack_zpaq "$file" "$dest" "$(dirname -- "$dest")" ;;
                tar_zst) _unpack_have zstd  || { _unpack_missing zstd "$file"; return 1; }
                         # Piped through zstd rather than trusting tar to
                         # detect it, since BusyBox and older GNU tar can't
                         if [ "$_unpack_verbose" -eq 1 ]; then
                             zstd -dcq "$file" < /dev/null | tar -xvf - -C "$dest"
                         else
                             zstd -dcq "$file" < /dev/null | tar -xf - -C "$dest" > /dev/null
                         fi
                         ;;
            esac
            ;;
        gz)  _unpack_have gzip  || { _unpack_missing gzip "$file"; return 1; }
             gzip -dc "$file" > "$dest/$stem" ;;
        bz2) _unpack_have bzip2 || { _unpack_missing bzip2 "$file"; return 1; }
             bzip2 -dc "$file" > "$dest/$stem" ;;
        xz)  _unpack_have xz    || { _unpack_missing xz "$file"; return 1; }
             xz -dc "$file" > "$dest/$stem" ;;
        zst) _unpack_have zstd  || { _unpack_missing zstd "$file"; return 1; }
             zstd -dcq "$file" > "$dest/$stem" ;;
        bz3) _unpack_have bzip3 || { _unpack_missing bzip3 "$file"; return 1; }
             bzip3 -d -c "$file" > "$dest/$stem" ;;
        rar)
            # -p- fails a passworded archive right away instead of asking
            if _unpack_have unrar; then
                _unpack_run unrar x -or -y -p- "$file" "$dest/"
            elif _unpack_have rar; then
                _unpack_run rar x -or -y -p- "$file" "$dest/"
            else
                z=$(_unpack_7zbin) || { _unpack_missing "unrar or 7z" "$file"; return 1; }
                [ "$z" = "7za" ] && { _unpack_missing unrar "$file"; return 1; }
                _unpack_run "$z" x -aou -y -bd "-o$dest" "$file"
            fi
            ;;
        zip|7z|split)
            z=$(_unpack_7zbin) || { _unpack_missing 7z "$file"; return 1; }
            _unpack_run "$z" x -aou -y -bd "-o$dest" "$file"
            ;;
        *)
            _unpack_warn "internal error: unhandled kind '$kind'"
            return 1
            ;;
    esac
}

# Scan a directory for archives worth unpacking. With walk=1 the whole tree
# below it is searched, otherwise only its top level.
_unpack_dir() {
    local dir="$1" depth="$2" walk="${3:-0}"
    local rc=0 f="" b="" bl=""
    local -a found=() limit=()

    # -mindepth and -maxdepth are not POSIX, but GNU, BSD and BusyBox find
    # all have them
    if [ "$walk" -eq 0 ]; then
        limit=(-maxdepth 1)
    fi

    # Collect the listing first. Unpacking writes new files into this same
    # directory and deletes volumes from it, so reading find's output while
    # that happens could hand back a file twice or one that's already gone.
    while IFS= read -r -d '' f; do
        found+=("$f")
    done < <(find "$dir" -mindepth 1 "${limit[@]}" -type f -print0)

    for f in "${found[@]}"; do
        # Removed as a sibling volume, or already unpacked as a nested result
        [ -f "$f" ] || continue
        b="${f##*/}"
        bl="${b,,}"
        _unpack_kind "$bl" >/dev/null 2>&1 || continue
        # These need a password, so only when they're named on their own
        case "$bl" in *.gpg|*.gpg.001) continue ;; esac
        if _unpack_is_continuation "$bl"; then
            continue
        fi
        _unpack_one "$f" "$depth" || rc=1
    done

    return "$rc"
}

# Ask for the password and take it off $1 into $2. $3 is the name to show.
_unpack_decrypt() {
    local pw=""
    printf 'Password for %s: ' "$3" >&2
    IFS= read -r -s pw || pw=""
    printf '\n' >&2
    if ! gpg -d --batch --yes --quiet --pinentry-mode loopback --no-symkey-cache --passphrase-fd 3 \
        -o "$2" -- "$1" 3< <(printf '%s' "$pw") 2>/dev/null; then
        _unpack_warn "wrong password for '$3', or the file is damaged"
        return 1
    fi
}

_unpack_one() {
    local target="$1" depth="$2"
    # A leading - could pass for an option, tar takes "Live: 1999.tar" for a
    # file on a host called Live, and @ marks a list file for 7z and rar
    case "$target" in
        /*|./*|../*) ;;
        -*|@*|*:*) target="./$target" ;;
    esac

    if [ "$depth" -gt "$_unpack_maxdepth" ]; then
        _unpack_warn "depth limit ($_unpack_maxdepth) reached, leaving '$target' packed"
        return 1
    fi

    if [ -d "$target" ]; then
        _unpack_dir "$target" "$depth" "$_unpack_recurse"
        return
    fi
    if [ ! -f "$target" ]; then
        _unpack_warn "'$target' is not a regular file or directory"
        return 1
    fi

    local dir="" base="" lb=""
    dir=$(dirname -- "$target")
    base=$(basename -- "$target")
    lb="${base,,}"

    if _unpack_is_continuation "$lb"; then
        _unpack_info "skipping '$base': part of a multi-volume set, unpack the first volume instead"
        return 0
    fi

    local kind=""
    kind=$(_unpack_kind "$lb") || {
        _unpack_warn "unsupported archive format: '$target'"
        return 1
    }

    local stem=""
    stem=$(_unpack_strip_suffix "$base")
    [ -n "$stem" ] || stem="${base}.out"

    # src is what gets opened. Parts are joined and passwords taken off first,
    # which makes it a temp file instead of the archive itself.
    local src="$target" stage="" whole="$base" parts=0 packed=""
    _unpack_outer_list=""
    _unpack_sums_ok=0
    if [ "$kind" = split ]; then
        # Parts of something that isn't on this list (movie.mkv.001) still go
        # to 7z, which joins them
        whole="$stem"
        packed=$(_unpack_kind "${whole,,}") || packed=""
        case "$packed" in ""|split|zip|7z|rar) packed="" ;; *) parts=1 ;; esac
    fi
    if [ "$_unpack_dry" -eq 0 ]; then
        if ! _unpack_check_outer "$dir" "$whole" "$([ "$kind" = split ] && printf 1 || printf 0)"; then
            _unpack_warn "'$whole' left as it is"
            return 1
        fi
    fi
    if [ "$parts" -eq 1 ]; then
        kind="$packed"
        stem=$(_unpack_strip_suffix "$whole")
        [ -n "$stem" ] || stem="${whole}.out"
        if [ "$_unpack_dry" -eq 0 ]; then
            _unpack_new_stage "$dir" || return 1
            stage="$_unpack_stage"
            src="$stage/joined"
            if ! _unpack_join "$dir" "$whole" "$src"; then
                rm -rf -- "$stage"
                _unpack_warn "'$whole' left as it is"
                return 1
            fi
        fi
    fi
    if [ "$kind" = gpg ]; then
        if [ "$depth" -gt 0 ] || [ ! -t 0 ]; then
            _unpack_warn "'$base' needs a password. Run unpack on it by itself, in a terminal."
            [ -z "$stage" ] || rm -rf -- "$stage"
            return 1
        fi
        whole="${whole%.*}"
        kind=$(_unpack_kind "${whole,,}")
        if [ "$_unpack_dry" -eq 0 ]; then
            _unpack_have gpg || { _unpack_missing gpg "$target"; return 1; }
            if [ -z "$stage" ]; then
                _unpack_new_stage "$dir" || return 1
                stage="$_unpack_stage"
            fi
            if ! _unpack_decrypt "$src" "$stage/plain" "$whole"; then
                rm -rf -- "$stage"
                return 1
            fi
            [ "$src" = "$target" ] || rm -f -- "$src"
            src="$stage/plain"
        fi
    fi

    # Bare single-file compressors produce one file, not a tree, so they are
    # decompressed alongside the archive instead of into a new directory.
    local out=""
    if [ "$kind" = gz ] || [ "$kind" = bz2 ] || [ "$kind" = xz ] || [ "$kind" = zst ] || [ "$kind" = bz3 ]; then
        out=$(_unpack_unique_path "$dir/$stem")
        if [ "$_unpack_dry" -eq 1 ]; then
            _unpack_info "would decompress '$target' -> '$out'"
            return 0
        fi
        if _unpack_extract "$src" "$dir" "$kind" "${out##*/}"; then
            [ -z "$stage" ] || rm -rf -- "$stage"
            _unpack_info "decompressed '$base' -> '${out##*/}'"
            if [ "$_unpack_keep" -eq 0 ]; then
                if [ "$parts" -eq 1 ]; then _unpack_delete_set "$dir" "$whole" split; else rm -f -- "$target"; fi
                [ -z "$_unpack_outer_list" ] || rm -f -- "$_unpack_outer_list"
            fi
            local outlb=""
            outlb="${out##*/}"
            outlb="${outlb,,}"
            if _unpack_kind "$outlb" >/dev/null 2>&1; then
                _unpack_one "$out" $((depth + 1)) || return 1
            fi
            return 0
        fi
        [ -z "$stage" ] || rm -rf -- "$stage"
        _unpack_warn "decompression failed for '$target', source kept"
        rm -f -- "$out" 2>/dev/null
        return 1
    fi

    # Volume set bookkeeping. vol_prefix is matched literally, not as a glob.
    local vol_prefix="" vol_mode=""
    if [ "$parts" -eq 1 ]; then vol_prefix="${base%.*}"; vol_mode="split"; fi
    case "$kind" in
        split)
            vol_prefix="$stem"
            vol_mode="split"
            local inner="$stem"
            stem=$(_unpack_strip_suffix "$inner")
            [ -n "$stem" ] || stem="$inner"
            ;;
        zip) vol_prefix="$stem"; vol_mode="zip" ;;
        7z)  vol_prefix="$stem"; vol_mode="sevenz" ;;
        rar)
            vol_prefix="$stem"
            case "$lb" in
                *.part[0-9]*.rar) vol_mode="rar_part" ;;
                *) vol_mode="rar_old" ;;
            esac
            ;;
    esac

    local dest=""
    dest=$(_unpack_unique_path "$dir/$stem")

    if [ "$_unpack_dry" -eq 1 ]; then
        _unpack_info "would unpack '$target' -> '$dest/'"
        return 0
    fi

    if ! mkdir -p -- "$dest"; then
        [ -z "$stage" ] || rm -rf -- "$stage"
        _unpack_warn "could not create '$dest'"
        return 1
    fi

    if _unpack_extract "$src" "$dest" "$kind" "$stem"; then
        [ -z "$stage" ] || rm -rf -- "$stage"
        # Before anything that came out is opened, moved or deleted
        if ! _unpack_check_inner "$dest"; then
            _unpack_warn "'$base' is kept, and what came out is in '$dest/'"
            return 1
        fi
        _unpack_sums_ok=1
        if ! _unpack_lift "$dest" "$dir" "$stem"; then
            _unpack_warn "'$base' is kept"
            return 1
        fi
        if [ -d "$_unpack_final" ]; then
            _unpack_info "unpacked '$base' -> '$_unpack_final/'"
        else
            _unpack_info "unpacked '$base' -> '$_unpack_final'"
        fi
        local lifted="$_unpack_lifted"
        dest="$_unpack_final"
        if [ "$_unpack_keep" -eq 0 ]; then
            if [ -n "$vol_mode" ]; then
                _unpack_delete_set "$dir" "$vol_prefix" "$vol_mode"
            else
                rm -f -- "$target"
            fi
            [ -z "$_unpack_outer_list" ] || rm -f -- "$_unpack_outer_list"
        fi
        if [ -f "$dest" ]; then
            local destlb="${dest##*/}"
            destlb="${destlb,,}"
            case "$destlb" in *.gpg|*.gpg.001) return 0 ;; esac
            if _unpack_kind "$destlb" >/dev/null 2>&1; then
                _unpack_one "$dest" $((depth + 1)) || return 1
            fi
            return 0
        fi
        # Not for a folder that was in the archive, which may well be empty
        if [ -z "$lifted" ] && rmdir -- "$dest" 2>/dev/null; then
            _unpack_warn "'$base' contained nothing"
            return 0
        fi
        # Search everything that came out, subfolders included
        _unpack_dir "$dest" $((depth + 1)) 1 || return 1
        return 0
    fi

    [ -z "$stage" ] || rm -rf -- "$stage"
    _unpack_warn "extraction failed for '$target', sources kept"
    # $dest did not exist before this call, so removing it is safe. It only
    # survives if the extractor left partial output behind.
    if ! rmdir -- "$dest" 2>/dev/null; then
        _unpack_warn "partial output left in '$dest/'"
    fi
    return 1
}

main() {
    local opt="" rc=0 t=""

    if ! _unpack_have find; then
        _unpack_warn "missing required commands: find"
        return 1
    fi

    while getopts ':knvrd:h-:' opt; do
        case "$opt" in
            k) _unpack_keep=1 ;;
            n) _unpack_dry=1 ;;
            v) _unpack_verbose=1 ;;
            r) _unpack_recurse=1 ;;
            d) _unpack_maxdepth="$OPTARG" ;;
            h) _unpack_usage; return 0 ;;
            -)
                case "$OPTARG" in
                    help) _unpack_usage; return 0 ;;
                    *) _unpack_warn "unknown option --$OPTARG"; return 2 ;;
                esac
                ;;
            :) _unpack_warn "option -$OPTARG requires an argument"; return 2 ;;
            *) _unpack_warn "unknown option -$OPTARG"; return 2 ;;
        esac
    done
    shift $((OPTIND - 1))

    if ! [[ $_unpack_maxdepth =~ ^[0-9]+$ ]]; then
        _unpack_warn "-d needs a non-negative integer"
        return 2
    fi
    if [ "$#" -eq 0 ]; then
        _unpack_usage >&2
        return 2
    fi

    for t in "$@"; do
        _unpack_one "$t" 0 || rc=1
    done
    return "$rc"
}

main "$@"
