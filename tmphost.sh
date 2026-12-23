#!/usr/bin/env bash
#
# tmphost - point a domain, and its www name, at an IP you pick, for as long
# as you need it. In place of editing the hosts file by hand.
#
# Usage: tmphost [-k] <domain> <ip>
#        tmphost -b <domain> <ip>
#        tmphost -c
#   -k, --keep      leave the entry in the hosts file until "tmphost -c"
#   -b, --browser   don't touch the hosts file, open a throwaway browser window
#                   that goes to that IP. No root needed
#   -c, --clear     remove every entry tmphost has added
#
# Without -b it edits the hosts file (asking sudo for root itself), waits, and
# takes the entry back out when you press Enter.

# Strict mode and exit would leak into the calling shell, so refuse to be sourced.
(return 0 2>/dev/null) && { printf 'tmphost: run this as a command, do not source it\n' >&2; return 1; }

set -euo pipefail

prog=tmphost
HOSTS=/etc/hosts
TAG='# tmphost'

# -b uses the first of these that's installed. Chromium-based only, since
# Firefox has no launch flag for pointing one domain at an IP.
BROWSERS=(
    brave-origin brave-origin-beta brave-origin-nightly brave-browser brave
    chromium chromium-browser google-chrome google-chrome-stable
    vivaldi vivaldi-stable microsoft-edge microsoft-edge-stable
)

MODE=hold
DOMAIN=""
IP=""
BROWSER=()

# Set only while there's something to undo
ENTRY=""
PROFILE=""

usage() {
    cat <<EOF
Usage: $prog [-k] <domain> <ip>
       $prog -b <domain> <ip>
       $prog -c
  Points <domain> and www.<domain> at <ip>, whichever of the two you give it.
  Edits $HOSTS (asking sudo for root itself), then takes the entry back out
  when you press Enter or Ctrl+C, or close the terminal.
  -k, --keep      leave the entry in until "$prog -c"
  -b, --browser   leave $HOSTS alone and open a throwaway browser window that
                  goes to <ip>. No root needed. Uses the first Chromium-based
                  browser it finds, or the one in \$TMPHOST_BROWSER
  -c, --clear     remove every entry $prog has added
EOF
}

die() {
    printf '%s: %s\n' "$prog" "$*" >&2
    exit 1
}

# Takes a pasted URL too: https://www.domain.tld/page becomes domain.tld
set_domain() {
    local LC_ALL=C name="$1" label='[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?'
    name="${name#*://}"
    name="${name%%/*}"
    name="${name%%:*}"
    name="${name%.}"
    name="${name,,}"
    if [[ "$name" == www.*.* ]]; then
        name="${name#www.}"
    fi
    [[ "$name" =~ ^$label(\.$label)+$ ]] ||
        die "not a domain name: $1 (accented domains need their xn-- form)"
    DOMAIN="$name"
}

is_ipv4() {
    # No leading zeros, since some programs read those as octal
    local octet='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
    [[ "$1" =~ ^$octet(\.$octet){3}$ ]]
}

is_ipv6() {
    local LC_ALL=C group='[0-9A-Fa-f]{1,4}' part parts count=0
    [[ "$1" =~ ^$group(:$group){7}$ ]] && return 0
    # Short form: one "::" standing in for at least one group
    [[ "$1" =~ ^($group(:$group)*)?::($group(:$group)*)?$ ]] || return 1
    IFS=: read -r -a parts <<<"$1"
    for part in "${parts[@]}"; do
        [ -z "$part" ] || count=$((count + 1))
    done
    [ "$count" -le 7 ]
}

set_ip() {
    is_ipv4 "$1" || is_ipv6 "$1" || die "not an IP address: $1"
    IP="$1"
}

# The first live hosts line that already covers either name, if there is one
existing_line() {
    [ -e "$HOSTS" ] || return 0
    LC_ALL=C awk -v bare="$DOMAIN" -v www="www.$DOMAIN" '
        {
            line = $0
            sub(/#.*/, "")
            for (i = 2; i <= NF; i++) {
                name = tolower($i)
                if (name == bare || name == www) { print line; exit }
            }
        }' "$HOSTS"
}

# With two entries for one name the old one can still win, so stop instead
refuse_if_taken() {
    local line
    line="$(existing_line)"
    case "$line" in
        "") ;;
        *"$TAG") die "already mapped: $line
Press Enter in the terminal that's holding it, or run: $prog -c" ;;
        *) die "$HOSTS already has this domain, so take this line out first: $line" ;;
    esac
}

# Re-run through sudo by full path. "sudo tmphost" can't work on distros whose
# sudo secure_path leaves out /usr/local/bin (RHEL and its clones, for one),
# since sudo never finds the command there. The whole script runs as root, not
# only the edit, so the undo never has to ask for a password: after a closed
# terminal nobody is left to type it.
become_root() {
    [ "$(id -u)" -ne 0 ] || return 0
    command -v sudo >/dev/null 2>&1 ||
        die "this edits $HOSTS and needs root, and sudo is missing. Run it as root, or use -b."
    local self
    case "$0" in
        /*) self="$0" ;;
        *) self="$PWD/$0" ;;
    esac
    printf '%s: this edits %s, asking sudo for root\n' "$prog" "$HOSTS" >&2
    exec sudo -- "$BASH" "$self" "$@"
}

# Closing a terminal can send more than one signal. A late one could kill the
# undo halfway and leave the hosts file cut short.
ignore_signals() {
    trap '' HUP INT TERM
}

add_line() {
    # A last line without a line break would swallow ours
    if [ -s "$HOSTS" ] && [ -n "$(tail -c 1 "$HOSTS")" ]; then
        printf '\n' >>"$HOSTS" || die "can't write to $HOSTS"
    fi
    printf '%s\n' "$1" >>"$HOSTS" || die "can't write to $HOSTS"
}

# Args: grep options and a pattern for the lines to drop. Writes into the
# existing file, since moving a new one over it loses its owner, permissions
# and labels, and can't work where the hosts file is a mount (containers).
drop_lines() {
    local kept
    ignore_signals
    kept="$(mktemp "${TMPDIR:-/tmp}/tmphost.XXXXXX")"
    # grep exits 1 when no lines are left, which is fine. 2 is a real error.
    LC_ALL=C grep -v "$@" "$HOSTS" >"$kept" || [ "$?" -eq 1 ] ||
        die "can't read $HOSTS"
    cat -- "$kept" >"$HOSTS" ||
        die "can't write to $HOSTS. What it should hold is in $kept"
    rm -f -- "$kept"
}

# shellcheck disable=SC2317,SC2329  # invoked via trap
undo() {
    if [ -n "$PROFILE" ]; then
        rm -rf -- "$PROFILE"
    fi
    if [ -n "$ENTRY" ]; then
        drop_lines -xF -e "$ENTRY"
        # Last, and allowed to fail: the terminal may be gone already
        printf 'Removed. %s and www.%s are back to normal DNS.\n' "$DOMAIN" "$DOMAIN" 2>/dev/null || true
    fi
}

undo_on_exit() {
    trap undo EXIT
    trap 'ignore_signals; exit 129' HUP
    # The line break is for the ^C the terminal just printed
    trap 'ignore_signals; printf "\n" || true; exit 130' INT
    trap 'ignore_signals; exit 143' TERM
}

map_in_hosts() {
    local line="$IP $DOMAIN www.$DOMAIN $TAG"
    if [ "$MODE" = keep ]; then
        add_line "$line"
        printf '%s and www.%s now go to %s, until you run: %s -c\n' "$DOMAIN" "$DOMAIN" "$IP" "$prog"
        return 0
    fi
    undo_on_exit
    ENTRY="$line"
    add_line "$line"
    printf '%s and www.%s now go to %s\n' "$DOMAIN" "$DOMAIN" "$IP"
    printf '  http://%s/\n  http://www.%s/\n' "$DOMAIN" "$DOMAIN"
    printf 'Press Enter to undo. '
    # Ctrl+D makes read fail, and means the same thing
    read -r || printf '\n' 2>/dev/null || true
    ignore_signals
}

find_browser() {
    local name
    if [ -n "${TMPHOST_BROWSER:-}" ]; then
        # Split on spaces, so "flatpak run some.browser.Id" works
        read -r -a BROWSER <<<"$TMPHOST_BROWSER"
        command -v "${BROWSER[0]}" >/dev/null 2>&1 ||
            die "\$TMPHOST_BROWSER not found: ${BROWSER[0]}"
        return 0
    fi
    for name in "${BROWSERS[@]}"; do
        if command -v "$name" >/dev/null 2>&1; then
            BROWSER=("$name")
            return 0
        fi
    done
    die "no Chromium-based browser found. Set TMPHOST_BROWSER to yours, or leave out -b."
}

map_in_browser() {
    local target="$IP"
    [ "$(id -u)" -ne 0 ] || die "run -b as yourself, since Chromium won't start as root"
    find_browser
    # The browser wants IPv6 in brackets
    if [[ "$IP" == *:* ]]; then
        target="[$IP]"
    fi
    undo_on_exit
    # It has to be a separate profile. With the normal one, a browser that's
    # already open would take the URL and ignore the mapping.
    PROFILE="$(mktemp -d "${TMPDIR:-/tmp}/tmphost.XXXXXX")"
    printf '%s and www.%s go to %s in this window only. Close it when done.\n' "$DOMAIN" "$DOMAIN" "$IP"
    # password-store=basic keeps KWallet and GNOME Keyring from popping up
    "${BROWSER[@]}" \
        --user-data-dir="$PROFILE" \
        --no-first-run \
        --no-default-browser-check \
        --password-store=basic \
        --host-resolver-rules="MAP $DOMAIN $target,MAP www.$DOMAIN $target" \
        "http://$DOMAIN/" >/dev/null 2>&1 ||
        die "${BROWSER[*]} exited with an error"
}

clear_entries() {
    if ! LC_ALL=C grep -q -e "$TAG\$" "$HOSTS" 2>/dev/null; then
        printf 'Nothing to remove.\n'
        return 0
    fi
    become_root "$@"
    printf 'Removing from %s:\n' "$HOSTS"
    LC_ALL=C grep -e "$TAG\$" "$HOSTS"
    drop_lines -e "$TAG\$"
}

main() {
    local -a orig_args=("$@")
    local missing=() cmd
    for cmd in awk cat grep id mktemp rm tail; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        die "missing required commands: ${missing[*]}"
    fi

    local opt
    while getopts ':kbch-:' opt; do
        case "$opt" in
            k) MODE=keep ;;
            b) MODE=browser ;;
            c) MODE=clear ;;
            h) usage; exit 0 ;;
            -)
                case "$OPTARG" in
                    keep) MODE=keep ;;
                    browser) MODE=browser ;;
                    clear) MODE=clear ;;
                    help) usage; exit 0 ;;
                    *) printf '%s: unknown option --%s\n' "$prog" "$OPTARG" >&2; usage >&2; exit 1 ;;
                esac
                ;;
            *) printf '%s: unknown option -%s\n' "$prog" "$OPTARG" >&2; usage >&2; exit 1 ;;
        esac
    done
    shift $((OPTIND - 1))

    if [ "$MODE" = clear ]; then
        if [ "$#" -gt 0 ]; then
            usage >&2
            exit 1
        fi
        clear_entries "${orig_args[@]}"
        exit 0
    fi

    if [ "$#" -ne 2 ]; then
        usage >&2
        exit 1
    fi
    set_domain "$1"
    set_ip "$2"

    if [ "$MODE" = browser ]; then
        map_in_browser
        exit 0
    fi

    refuse_if_taken
    if [ "$MODE" = hold ] && [ ! -t 0 ]; then
        die "no terminal to wait in. Use -k to leave the entry in place."
    fi
    become_root "${orig_args[@]}"
    map_in_hosts
}

main "$@"
