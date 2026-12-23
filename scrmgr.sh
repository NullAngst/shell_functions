#!/usr/bin/env bash
#
# scrmgr - single entry point for managing GNU screen sessions.
#
# Usage:
#   scrmgr start <name>    Start a new named session
#   scrmgr resume <name>   Reattach to an existing session, detaching it elsewhere first
#   scrmgr kill <name>     Kill a session from the outside
#   scrmgr list            List active sessions
#   scrmgr wipe            Remove dead sessions from the list
#
# <name> has to be the whole name. For two sessions with the same name, use
# the PID.NAME that "scrmgr list" shows.

# Strict mode and exit would leak into the calling shell, so refuse to be sourced.
(return 0 2>/dev/null) && { printf 'scrmgr: run this as a command, do not source it\n' >&2; return 1; }

set -euo pipefail

prog=scrmgr

usage() {
    printf 'Usage: %s <start|resume|kill|list|wipe> [session_name]\n' "$prog"
    printf '  start <name>   Start a new named session\n'
    printf '  resume <name>  Reattach to an existing session\n'
    printf '  kill <name>    Kill a session from the outside\n'
    printf '  list           List active sessions\n'
    printf '  wipe           Remove dead sessions from the list\n'
    printf '  Inside screen: CTRL+A then \\ kills the session, CTRL+A then d detaches\n'
}

need_name() {
    if [ -z "${1:-}" ]; then
        printf 'Usage: %s %s <session_name>\n' "$prog" "$2" >&2
        exit 1
    fi
}

# Set session to the PID.NAME of the one session called exactly $1. screen
# itself matches the start of a name, so with no session called "web",
# "kill web" would take "webserver" down instead.
find_session() {
    local want="$1" id
    local -a hits=()
    # Rows look like "<tab>1234.name<tab>(date)<tab>(Detached)"
    while IFS=$'\t' read -r id _; do
        [[ $id =~ ^[0-9]+\. ]] || continue
        if [ "${id#*.}" = "$want" ] || [ "$id" = "$want" ] || [ "${id%%.*}" = "$want" ]; then
            hits+=("$id")
        fi
    done < <(LC_ALL=C screen -list || true)

    if [ "${#hits[@]}" -eq 0 ]; then
        printf '%s: no session called "%s". See: %s list\n' "$prog" "$want" "$prog" >&2
        exit 1
    fi
    if [ "${#hits[@]}" -gt 1 ]; then
        printf '%s: more than one session is called "%s". Use one of these:\n' "$prog" "$want" >&2
        printf '  %s\n' "${hits[@]}" >&2
        exit 1
    fi
    session="${hits[0]}"
}

main() {
    local session=""

    if ! command -v screen >/dev/null 2>&1; then
        printf '%s: missing required commands: screen\n' "$prog" >&2
        exit 1
    fi

    local opt
    while getopts ':h-:' opt; do
        case "$opt" in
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

    local cmd="${1:-}"
    if [ "$#" -gt 0 ]; then
        shift
    fi

    case "$cmd" in
        start)
            need_name "${1:-}" start
            screen -S "$1"
            ;;
        resume)
            need_name "${1:-}" resume
            find_session "$1"
            # -d -r detaches the session wherever it is attached, then reattaches it here
            screen -d -r "$session"
            ;;
        kill)
            need_name "${1:-}" kill
            find_session "$1"
            screen -X -S "$session" quit
            ;;
        list)
            # screen -list exits non-zero whenever there are no live sessions,
            # which is an answer, not an error
            screen -list || true
            ;;
        wipe)
            screen -wipe || true
            ;;
        *)
            usage >&2
            exit 1
            ;;
    esac
}

main "$@"
