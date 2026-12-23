#!/usr/bin/env bash
#
# Tests tmphost: what ends up in the hosts file, that it comes back out again
# however the script is stopped, what it refuses, and what -b tells the browser.
#
# Your real hosts file is never touched. The script is copied with its HOSTS
# line pointed at a file in a temp folder, a fake id says who's running it, and
# a fake browser writes down its arguments. Nothing here needs or gets root.
#
# Waiting for Enter needs a terminal, which "script" (util-linux) provides.
# Without it that part is skipped, unless TH_REQUIRE=1 (CI sets that).
#
# Run it from anywhere: bash tests/tmphost_test.sh

set -euo pipefail
unset CDPATH

here="$(cd -- "$(dirname -- "$0")" && pwd -P)"
repo="$(cd -- "$here/.." && pwd -P)"

work="$(mktemp -d "${TMPDIR:-/tmp}/tmphost_test.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT

hosts="$work/hosts"
th="$work/tmphost.sh"
mkdir -p -- "$work/bin" "$work/tmp"
# Its temp files go here, so leftovers can be counted
export TMPDIR="$work/tmp"

sed "s|^HOSTS=/etc/hosts\$|HOSTS=$hosts|" "$repo/tmphost.sh" >"$th"
if ! grep -q "^HOSTS=$hosts\$" "$th"; then
    printf "FAIL  couldn't point the copy at a test hosts file, stopping here\n" >&2
    exit 1
fi

cat >"$work/bin/id" <<'EOF'
#!/bin/sh
printf '%s\n' "${FAKE_UID:-0}"
EOF
cat >"$work/bin/fake_browser" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$BROWSER_RECORD"
for arg in "$@"; do
    case "$arg" in
        --user-data-dir=*) [ -d "${arg#*=}" ] && printf 'profile exists\n' >>"$BROWSER_RECORD" ;;
    esac
done
exit "${FAKE_BROWSER_EXIT:-0}"
EOF
chmod 755 -- "$work/bin/id" "$work/bin/fake_browser"
export PATH="$work/bin:$PATH"
export BROWSER_RECORD="$work/browser_args"

pass=0
failed=0
ok() { pass=$((pass + 1)); printf 'ok    %s\n' "$1"; }
bad() { failed=$((failed + 1)); printf 'FAIL  %s\n' "$1" >&2; }

# same DESC GOT WANT
same() {
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got \"$2\", wanted \"$3\""; fi
}
# passes DESC CMD...: CMD has to succeed
passes() {
    local d="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi
}
# refuses DESC ARGS...: tmphost has to fail and leave the hosts file alone
refuses() {
    local d="refuses $1"; shift
    cp -- "$hosts" "$work/before"
    if bash "$th" "$@" >/dev/null 2>&1 </dev/null; then
        bad "$d (it succeeded)"
    elif cmp -s "$work/before" "$hosts"; then
        ok "$d"
    else
        bad "$d (it changed the hosts file)"
    fi
}
# fresh: a hosts file with an odd byte or two in a comment
fresh() {
    printf '127.0.0.1 localhost\n# caf\303\251 \351\n10.0.0.5 nas # the box\n' >"$hosts"
    cp -- "$hosts" "$work/original"
}
unchanged() { cmp -s "$work/original" "$hosts"; }
last_line() { tail -n 1 "$hosts"; }

printf '## adding and clearing\n'
want='203.0.113.10 example.com www.example.com # tmphost'
for given in example.com www.example.com EXAMPLE.com https://www.example.com/page?x=1 example.com:8443; do
    fresh
    bash "$th" -k "$given" 203.0.113.10 >/dev/null
    same "$given maps both names" "$(last_line)" "$want"
done
refuses "a domain that's already mapped" -k example.com 203.0.113.99
refuses "its www name too" -k www.example.com 203.0.113.99
ln -- "$hosts" "$work/same_file"
bash "$th" -k second.example 0.0.0.0 >/dev/null
out="$(bash "$th" -c)"
passes "-c removes every entry and nothing else" unchanged
same "-c lists what it removed" "$(printf '%s\n' "$out" | grep -c '# tmphost$')" 2
passes "the hosts file is edited in place" test "$hosts" -ef "$work/same_file"
same "-c with nothing to remove" "$(bash "$th" -c)" "Nothing to remove."

printf '10.0.0.5 nas' >"$hosts"
bash "$th" -k example.com 203.0.113.10 >/dev/null
same "a last line with no line break stays whole" "$(head -n 1 "$hosts")" "10.0.0.5 nas"
same "and ours gets its own" "$(last_line)" "$want"

printf '10.0.0.5 foo Example.COM # mine\n#10.0.0.6 other.example\n' >"$hosts"
refuses "a domain you mapped by hand" -k example.com 203.0.113.10
passes "a commented-out line doesn't count" bash "$th" -k other.example 203.0.113.10

printf '\n## refusing bad input\n'
fresh
refuses "no arguments"
refuses "a domain with no IP" -k example.com
refuses "the two swapped" -k 203.0.113.10 example.com
refuses "a bare word" -k localhost 203.0.113.10
refuses "a space in the domain" -k 'exam ple.com' 203.0.113.10
refuses "a line break in the domain" -k $'example.com\n6.6.6.6 bank.example' 203.0.113.10
refuses "a line break in the IP" -k example.com $'203.0.113.10\n6.6.6.6 bank.example'
refuses "an accented domain" -k $'caf\303\251.example' 203.0.113.10
refuses "a domain starting with a hyphen" -k -- -bad.example 203.0.113.10
refuses "an unknown option" -z example.com 203.0.113.10
for ip in 256.1.1.1 1.2.3 01.2.3.4 1:2:3 1::2::3 ::: 12345:: 1:2:3:4:5:6:7:8:: fe80::1%eth0; do
    refuses "$ip" -k example.com "$ip"
done
refuses "to wait where there's no terminal" example.com 203.0.113.10
for ip in 0.0.0.0 255.255.255.255 :: ::1 2001:db8:: 1:2:3:4:5:6:7:: 1:2:3:4:5:6:7:8; do
    fresh
    bash "$th" -k example.com "$ip" >/dev/null || true
    same "takes $ip" "$(last_line)" "$ip example.com www.example.com # tmphost"
done

printf '\n## browser\n'
fresh
export TMPHOST_BROWSER="fake_browser --extra"
FAKE_UID=1000 bash "$th" -b www.example.com 203.0.113.10 >/dev/null
passes "maps both names" grep -qx -e '--host-resolver-rules=MAP example.com 203.0.113.10,MAP www.example.com 203.0.113.10' "$BROWSER_RECORD"
passes "opens the site" grep -qx 'http://example.com/' "$BROWSER_RECORD"
passes "keeps the options in TMPHOST_BROWSER" grep -qx -e '--extra' "$BROWSER_RECORD"
passes "gives it a profile of its own" grep -qx 'profile exists' "$BROWSER_RECORD"
FAKE_UID=1000 bash "$th" --browser example.com 2001:db8::1 >/dev/null
passes "puts IPv6 in brackets" grep -qx -e '--host-resolver-rules=MAP example.com \[2001:db8::1\],MAP www.example.com \[2001:db8::1\]' "$BROWSER_RECORD"
passes "leaves the hosts file alone" unchanged
FAKE_UID=1000 FAKE_BROWSER_EXIT=1 refuses "to call a failed browser a success" -b example.com 203.0.113.10
FAKE_UID=0 refuses "to run the browser as root" -b example.com 203.0.113.10
FAKE_UID=1000 TMPHOST_BROWSER=not_a_browser refuses "a TMPHOST_BROWSER that isn't there" -b example.com 203.0.113.10
unset TMPHOST_BROWSER

if ! command -v script >/dev/null 2>&1; then
    if [ "${TH_REQUIRE:-0}" = 1 ]; then
        bad "waiting for Enter needs script"
    else
        printf '\nskip  waiting for Enter: needs script\n'
    fi
else
    printf '\n## waiting, then undoing\n'
    keys="$work/keys"
    mkfifo "$keys"
    exec 9<>"$keys"
    export TH="$th" PIDFILE="$work/pid"

    # start: runs tmphost in a terminal of its own and waits for the entry.
    # Sets term_pid (the terminal), and th_pid (tmphost).
    start() {
        local n=0
        fresh
        rm -f -- "$PIDFILE"
        : >"$work/screen"
        # Without job control, bash starts background jobs with Ctrl+C ignored
        set -m
        # shellcheck disable=SC2016  # the shell inside script expands these
        script -qec 'printf "%s\n" "$$" >"$PIDFILE"; exec bash "$TH" example.com 203.0.113.10' /dev/null <&9 >"$work/screen" 2>&1 &
        term_pid=$!
        set +m
        # So bash doesn't report the one that gets killed
        disown "$term_pid"
        until grep -q 'Press Enter' "$work/screen"; do
            n=$((n + 1))
            [ "$n" -le 100 ] || { bad "tmphost never started waiting"; return 1; }
            sleep 0.1
        done
        th_pid="$(cat -- "$PIDFILE")"
        same "while it waits, the entry is there" "$(last_line)" "$want"
    }
    # undone DESC: waits for tmphost to go, then checks the hosts file
    undone() {
        local n=0
        while kill -0 "$th_pid" 2>/dev/null; do
            n=$((n + 1))
            [ "$n" -le 100 ] || { bad "$1: still running"; kill -9 "$th_pid"; return; }
            sleep 0.1
        done
        passes "$1" unchanged
    }

    start && { printf '\n' >&9; undone "Enter undoes it"; }
    start && { printf '\003' >&9; undone "Ctrl+C undoes it"; }
    start && { printf '\003\003\003\003' >&9; undone "Ctrl+C four times over undoes it"; }
    start && { printf '\004' >&9; undone "Ctrl+D undoes it"; }
    start && { kill "$th_pid"; undone "kill undoes it"; }
    start && { kill -9 "$term_pid"; undone "closing the terminal undoes it"; }
    exec 9>&-
fi

same "no temp files left behind" "$(find "$work/tmp" -mindepth 1 | wc -l | tr -d ' ')" 0

printf '\n%s passed, %s failed\n' "$pass" "$failed"
[ "$failed" -eq 0 ]
