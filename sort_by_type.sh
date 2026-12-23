#!/usr/bin/env bash
#
# sort_by_type - pull files out of the subfolders of a directory and sort
# them into Category/extension folders (Video/mkv, Audio/flac, Text/srt, ...)
# inside that directory.
#
# Usage: sort_by_type [-d N] [-l] [-a] [-c] [-n] [-r] [-q] [dir]
#   -d N   how many folder levels down to look (default 1, 0 = unlimited)
#   -l     also sort loose files sitting directly in dir
#   -a     include hidden files and folders
#   -c     copy instead of move
#   -n     dry run
#   -r     remove folders left empty after the move
#   -q     quiet, only print the summary
#
# A file never overwrites another one. If the destination already has a file
# with that name, the new one gets a _1, _2, ... suffix.

# Strict mode and exit would leak into the calling shell, so refuse to be sourced.
(return 0 2>/dev/null) && { printf 'sort_by_type: run this as a command, do not source it\n' >&2; return 1; }

set -euo pipefail
# An exported CDPATH can send cd to a different folder of the same name
unset CDPATH

prog=sort_by_type

# Top-level folders this script creates. Anything already inside them is
# left alone, so a second run does not reshuffle sorted files.
categories=(Audio Video Images Text Documents Archives Other)

usage() {
    printf 'Usage: %s [-d N] [-l] [-a] [-c] [-n] [-r] [-q] [dir]\n' "$prog"
    printf '  Moves files out of the subfolders of dir (default: current directory)\n'
    printf '  into Category/extension folders inside it, like Video/mkv or Audio/flac.\n'
    printf '  -d N   how many folder levels down to look (default 1, 0 = unlimited)\n'
    printf '  -l     also sort loose files sitting directly in dir\n'
    printf '  -a     include hidden files and folders (skipped by default)\n'
    printf '  -c     copy instead of move\n'
    printf '  -n     dry run, only print what would happen\n'
    printf '  -r     remove folders left empty after the move\n'
    printf '  -q     quiet, only print the summary\n'
    printf '  Categories: %s\n' "${categories[*]}"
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

# Sets $category from a lowercase extension. Leaves it empty if unknown.
category_for_ext() {
    case "$1" in
        mp3 | flac | wav | ogg | oga | opus | m4a | m4b | aac | wma | aiff | aif | \
        alac | ape | wv | mka | mid | midi | amr | dsf | dff | ac3 | dts | mpc)
            category=Audio ;;
        mp4 | mkv | avi | mov | wmv | flv | webm | m4v | mpg | mpeg | ts | m2ts | \
        mts | vob | 3gp | ogv | divx | rm | rmvb | asf | f4v | dv)
            category=Video ;;
        jpg | jpeg | png | gif | bmp | tif | tiff | webp | heic | heif | avif | \
        svg | ico | jxl | psd | xcf | raw | dng | cr2 | cr3 | nef | arw | orf | rw2)
            category=Images ;;
        txt | md | log | csv | tsv | json | xml | yaml | yml | toml | ini | conf | \
        cfg | srt | ass | ssa | vtt | sub | nfo | cue | m3u | m3u8 | html | htm | \
        css | js | sh | py | c | h | cpp | go | rs | java | sql)
            category=Text ;;
        pdf | doc | docx | odt | rtf | xls | xlsx | ods | ppt | pptx | odp | \
        epub | mobi | azw3 | djvu | cbz | cbr)
            category=Documents ;;
        zip | rar | 7z | tar | gz | bz2 | xz | zst | tgz | lz | lzma | iso | img | \
        dmg | cab | tar.*)
            category=Archives ;;
        *)
            category="" ;;
    esac
}

# Sets $category from the file's contents using file(1).
category_for_mime() {
    local mime
    mime="$(LC_ALL=C file -b --mime-type -- "$1" 2>/dev/null)" || mime=""
    case "$mime" in
        audio/*) category=Audio ;;
        video/*) category=Video ;;
        image/*) category=Images ;;
        text/* | application/json | application/xml | application/x-shellscript | \
        application/javascript)
            category=Text ;;
        application/zip | application/gzip | application/x-tar | \
        application/x-7z-compressed | application/x-xz | application/x-bzip2 | \
        application/zstd | application/vnd.rar | application/x-rar* | \
        application/x-iso9660-image)
            category=Archives ;;
        application/pdf | application/epub+zip | application/msword | \
        application/vnd.openxmlformats* | application/vnd.oasis.opendocument*)
            category=Documents ;;
        *) category=Other ;;
    esac
}

main() {
    local depth=1 loose=0 hidden=0 copy=0 dry=0 clean=0 quiet=0 opt
    local target="." have_file=0 min verb c f name lname ext dir dest
    # category is set by category_for_ext and category_for_mime, which see
    # this local through bash's dynamic scoping.
    local suffix stem i done_count=0 failed=0 category=""
    local -a excl=() find_args=() files=() dexcl=() dfind=()
    local -A planned=()

    need_cmds find mv cp mkdir rmdir

    while getopts ':d:lacnrqh-:' opt; do
        case "$opt" in
            d) depth="$OPTARG" ;;
            l) loose=1 ;;
            a) hidden=1 ;;
            c) copy=1 ;;
            n) dry=1 ;;
            r) clean=1 ;;
            q) quiet=1 ;;
            h) usage; exit 0 ;;
            -)
                case "$OPTARG" in
                    help) usage; exit 0 ;;
                    *) printf '%s: unknown option --%s\n' "$prog" "$OPTARG" >&2; usage >&2; exit 1 ;;
                esac
                ;;
            :) printf '%s: option -%s needs a value\n' "$prog" "$OPTARG" >&2; usage >&2; exit 1 ;;
            *) printf '%s: unknown option -%s\n' "$prog" "$OPTARG" >&2; usage >&2; exit 1 ;;
        esac
    done
    shift $((OPTIND - 1))

    if [ "$#" -gt 1 ]; then
        usage >&2
        exit 1
    fi
    if [ "$#" -eq 1 ]; then
        target="$1"
    fi

    case "$depth" in
        '' | *[!0-9]*)
            printf '%s: -d takes a whole number (0 = unlimited)\n' "$prog" >&2
            exit 1
            ;;
    esac
    # Plain base 10, or $(( )) would read 08 as a broken octal number
    depth=$((10#$depth))

    if [ "$copy" -eq 1 ] && [ "$clean" -eq 1 ]; then
        printf '%s: -r does nothing with -c, nothing gets emptied\n' "$prog" >&2
        clean=0
    fi

    # file(1) is optional. Without it, unknown extensions go to Other.
    if command -v file >/dev/null 2>&1; then
        have_file=1
    fi

    if [ ! -d "$target" ]; then
        printf '%s: directory "%s" does not exist\n' "$prog" "$target" >&2
        exit 1
    fi
    cd -- "$target" || exit 1

    # -mindepth and -maxdepth are not in older POSIX find, but GNU, BSD and
    # BusyBox find all have them.
    if [ "$loose" -eq 1 ]; then
        min=1
    else
        min=2
    fi

    for c in "${categories[@]}"; do
        excl+=(-o -path "./$c/*")
    done
    excl=("${excl[@]:1}")

    find_args=(. -mindepth "$min")
    if [ "$depth" -gt 0 ]; then
        find_args+=(-maxdepth "$((depth + 1))")
    fi
    find_args+=(-type f ! \( "${excl[@]}" \))
    if [ "$hidden" -eq 0 ]; then
        find_args+=(! -path '*/.*')
    fi
    find_args+=(-print0)

    # Collect the full list first, so the moves below cannot change what is
    # being walked.
    mapfile -d '' files < <(find "${find_args[@]}")

    if [ "$dry" -eq 1 ]; then
        verb="would move"
        if [ "$copy" -eq 1 ]; then
            verb="would copy"
        fi
    elif [ "$copy" -eq 1 ]; then
        verb="copied"
    else
        verb="moved"
    fi

    for f in "${files[@]}"; do
        # Never sort this script into Text/sh.
        if [ "$f" -ef "$0" ]; then
            continue
        fi

        name="${f##*/}"
        lname="${name,,}"
        case "$lname" in
            *.tar.gz | *.tar.bz2 | *.tar.xz | *.tar.zst | *.tar.lz | *.tar.lzma)
                ext="tar.${lname##*.}" ;;
            ?*.*)
                ext="${lname##*.}" ;;
            *)
                ext="" ;;
        esac

        category=""
        if [ -n "$ext" ]; then
            category_for_ext "$ext"
        fi
        # .ts and .mts are also TypeScript, and only the contents can tell
        case "$ext" in
            ts | mts)
                if [ "$have_file" -eq 1 ]; then
                    category_for_mime "$f"
                    [ "$category" = Text ] || category=Video
                fi
                ;;
        esac
        if [ -z "$category" ]; then
            if [ "$have_file" -eq 1 ]; then
                category_for_mime "$f"
            else
                category=Other
            fi
        fi

        dir="$category/${ext:-no_ext}"
        dest="$dir/$name"

        # Never overwrite. On a name clash, add _1, _2, ... before the
        # extension. planned[] catches clashes between files in this run,
        # so the dry run shows the same names a real run would use.
        if [ -e "$dest" ] || [ -L "$dest" ] || [ -n "${planned[$dest]:-}" ]; then
            if [ -n "$ext" ]; then
                suffix="${name: -$((${#ext} + 1))}"
            else
                suffix=""
            fi
            stem="${name%"$suffix"}"
            i=1
            while :; do
                dest="$dir/${stem}_$i$suffix"
                if [ ! -e "$dest" ] && [ ! -L "$dest" ] && [ -z "${planned[$dest]:-}" ]; then
                    break
                fi
                i=$((i + 1))
            done
        fi
        planned[$dest]=1

        if [ "$dry" -eq 0 ]; then
            if ! mkdir -p -- "$dir"; then
                failed=$((failed + 1))
                continue
            fi
            if [ "$copy" -eq 1 ]; then
                cp -p -- "$f" "$dest" || { failed=$((failed + 1)); continue; }
            else
                mv -- "$f" "$dest" || { failed=$((failed + 1)); continue; }
            fi
        fi

        done_count=$((done_count + 1))
        if [ "$quiet" -eq 0 ]; then
            printf '%s: %s -> %s\n' "$verb" "${f#./}" "$dest"
        fi
    done

    if [ "$clean" -eq 1 ] && [ "$dry" -eq 0 ]; then
        for c in "${categories[@]}"; do
            dexcl+=(-o -path "./$c" -o -path "./$c/*")
        done
        dexcl=("${dexcl[@]:1}")

        dfind=(. -depth -mindepth 1)
        if [ "$depth" -gt 0 ]; then
            dfind+=(-maxdepth "$depth")
        fi
        dfind+=(-type d ! \( "${dexcl[@]}" \))
        if [ "$hidden" -eq 0 ]; then
            dfind+=(! -path '*/.*')
        fi
        # rmdir refuses non-empty folders, which is exactly the filter wanted
        # here. Its complaints about those are expected, so they are silenced.
        find "${dfind[@]}" -exec rmdir -- {} + 2>/dev/null || true
    fi

    printf '%s %d file(s)' "$verb" "$done_count"
    if [ "$failed" -gt 0 ]; then
        printf ', %d failed' "$failed"
    fi
    printf '\n'

    [ "$failed" -eq 0 ]
}

main "$@"
