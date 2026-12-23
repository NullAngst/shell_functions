#!/usr/bin/env bash
#
# moveav - sort files in a directory into images/, videos/ and audio/
# subfolders by extension.
#
# Usage: moveav [-R] [target_dir]
#   -R   recurse: sort every subdirectory on its own as well
#
# A file never overwrites another one. If the destination already has a file
# with that name, the moved one gets a _1, _2, ... suffix.

# Strict mode and exit would leak into the calling shell, so refuse to be sourced.
(return 0 2>/dev/null) && { printf 'moveav: run this as a command, do not source it\n' >&2; return 1; }

set -euo pipefail
# An exported CDPATH can send cd to a different folder of the same name
unset CDPATH
# Directory listings below are globs: empty matches vanish, dotfiles count
shopt -s nullglob dotglob

prog=moveav

usage() {
    printf 'Usage: %s [-R] [target_dir]\n' "$prog"
    printf '  Sorts media into images/, videos/ and audio/ (default: current directory).\n'
    printf '  -R   sort each subdirectory independently as well\n'
}

need_cmds() {
    local missing=() cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        printf '%s: missing required commands: %s\n' "$prog" "${missing[*]}" >&2
        exit 1
    fi
}

# Print the category for a file name, or nothing if it isn't media.
category_for() {
    local ext="${1##*.}"
    [ "$ext" != "$1" ] || return 0
    case "${ext,,}" in
        jpg|jpeg|png|gif|webp|bmp|tif|tiff|svg|heic|heif|avif|jxl) printf 'images' ;;
        mp4|mkv|avi|mov|wmv|flv|webm|m4v|mpg|mpeg|ts|m2ts|mts|3gp) printf 'videos' ;;
        mp3|wav|flac|m4a|ogg|oga|opus|aac|wma|aiff|aif|ape|wv) printf 'audio' ;;
    esac
}

# True for a .ts or .mts file that holds text: TypeScript source, not an MPEG
# transport stream. Without file(1) there's no telling, so it counts as video.
is_typescript() {
    case "${1,,}" in
        *.ts|*.mts) ;;
        *) return 1 ;;
    esac
    command -v file >/dev/null 2>&1 || return 1
    case "$(LC_ALL=C file -b --mime-type -- "$1" 2>/dev/null)" in
        text/*|application/javascript) return 0 ;;
    esac
    return 1
}

# A path in dir that does not exist yet, based on name.
free_name() {
    local dir="$1" name="$2" stem ext i=1
    if [ ! -e "$dir/$name" ] && [ ! -L "$dir/$name" ]; then
        printf '%s' "$dir/$name"
        return 0
    fi
    stem="${name%.*}"
    ext="${name##*.}"
    while [ -e "$dir/${stem}_$i.$ext" ] || [ -L "$dir/${stem}_$i.$ext" ]; do
        i=$((i + 1))
    done
    printf '%s' "$dir/${stem}_$i.$ext"
}

sort_dir() {
    local dir="$1" file name cat dest
    local -a files=()

    # Collect first, so the mkdir/mv below cannot change what is being listed.
    # Regular files only: a symlink stays where it is.
    for file in "$dir"/*; do
        if [ ! -f "$file" ] || [ -L "$file" ]; then
            continue
        fi
        files+=("$file")
    done

    for file in "${files[@]}"; do
        name="${file##*/}"
        cat="$(category_for "$name")"
        [ -n "$cat" ] || continue
        if is_typescript "$file"; then
            continue
        fi
        mkdir -p -- "$dir/$cat"
        dest="$(free_name "$dir/$cat" "$name")"
        mv -- "$file" "$dest"
        printf 'Moved: %s\nFrom:  %s\nTo:    %s\n\n' "$name" "$file" "$dest"
    done
}

main() {
    local recursive=0 target_dir="." opt d
    local -a dirs=()

    need_cmds find mkdir mv

    while getopts ':Rrh-:' opt; do
        case "$opt" in
            R|r) recursive=1 ;;
            h) usage; exit 0 ;;
            -)
                case "$OPTARG" in
                    help) usage; exit 0 ;;
                    *) printf '%s: unknown option --%s\n' "$prog" "$OPTARG" >&2; usage >&2; exit 1 ;;
                esac
                ;;
            *) printf '%s: unknown option -%s\n' "$prog" "$OPTARG" >&2; usage >&2; exit 1 ;;
        esac
    done
    shift $((OPTIND - 1))

    if [ "$#" -gt 1 ]; then
        usage >&2
        exit 1
    fi
    if [ "$#" -eq 1 ]; then
        target_dir="$1"
    fi

    if [ ! -d "$target_dir" ]; then
        printf '%s: directory "%s" does not exist\n' "$prog" "$target_dir" >&2
        exit 1
    fi
    target_dir="$(cd -P -- "$target_dir" && pwd -P)"

    if [ "$recursive" -eq 1 ]; then
        # Skip the category folders themselves, or a second run would sort
        # images/ into images/images/. The target itself always gets sorted,
        # even if it happens to be called images/. -mindepth is not POSIX,
        # but GNU, BSD and BusyBox find all have it.
        dirs=("$target_dir")
        while IFS= read -r -d '' d; do
            dirs+=("$d")
        done < <(find "$target_dir" -mindepth 1 -type d \( -name images -o -name videos -o -name audio \) -prune -o -type d -print0)
        for d in "${dirs[@]}"; do
            sort_dir "$d"
        done
    else
        sort_dir "$target_dir"
    fi
}

main "$@"
