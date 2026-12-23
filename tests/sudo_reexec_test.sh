#!/usr/bin/env bash
#
# Tests that the scripts which need root re-run themselves through sudo when
# started as a regular user: funcupdate, system_update, tmphost, ufw_tui,
# use_my_zsh.
#
# "sudo funcupdate" fails on distros whose sudo secure_path leaves out
# /usr/local/bin (RHEL and its clones, for one), so each script has to ask
# sudo itself, by full path, with the arguments it was given.
#
# Nothing here needs or gets root: a fake id says uid 1000, and a fake sudo
# writes down what it was asked to run and exits. A fake ufw stands in for
# ufw_tui's check that ufw is installed.
#
# Run it from anywhere: bash tests/sudo_reexec_test.sh

set -euo pipefail

here="$(cd -- "$(dirname -- "$0")" && pwd -P)"
repo="$(cd -- "$here/.." && pwd -P)"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/sudo_reexec_test.XXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT

fakebin="$tmp/bin"
mkdir -p -- "$fakebin"
record="$tmp/sudo_args"

cat >"$fakebin/id" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-u" ]; then
    printf '1000\n'
else
    printf 'uid=1000(tester) gid=1000(tester)\n'
fi
EOF

cat >"$fakebin/sudo" <<'EOF'
#!/usr/bin/env bash
: >"$SUDO_RECORD"
for arg in "$@"; do
    printf '%s\n' "$arg" >>"$SUDO_RECORD"
done
exit 0
EOF

printf '#!/bin/sh\nexit 0\n' >"$fakebin/ufw"
chmod 755 -- "$fakebin/id" "$fakebin/sudo" "$fakebin/ufw"

pass=0
fail=0

# check NAME SCRIPT ARGS...
# Runs the script as "uid 1000" and checks sudo got: -- BASH SCRIPT ARGS...
check() {
    local name="$1" script="$2"
    shift 2
    local -a want=(-- "$BASH" "$script" "$@") got=()
    rm -f -- "$record"
    if ! PATH="$fakebin:$PATH" SUDO_RECORD="$record" "$BASH" "$script" "$@" >/dev/null 2>&1; then
        printf 'FAIL %s: exited non-zero\n' "$name"
        fail=$((fail + 1))
        return
    fi
    if [ ! -f "$record" ]; then
        printf 'FAIL %s: sudo was never called\n' "$name"
        fail=$((fail + 1))
        return
    fi
    local line
    while IFS= read -r line; do
        got+=("$line")
    done <"$record"
    if [ "${want[*]}" = "${got[*]}" ] && [ "${#want[@]}" -eq "${#got[@]}" ]; then
        printf 'ok   %s\n' "$name"
        pass=$((pass + 1))
    else
        printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$name" "${want[*]}" "${got[*]}"
        fail=$((fail + 1))
    fi
}

check "funcupdate, no args" "$repo/funcupdate.sh"
check "funcupdate -l" "$repo/funcupdate.sh" -l
check "system_update --log" "$repo/system_update.sh" --log
check "tmphost -k tmphost-test.example 203.0.113.10" "$repo/tmphost.sh" -k tmphost-test.example 203.0.113.10
check "ufw_tui, no args" "$repo/ufw_tui.sh"
check "use_my_zsh -t amber -y" "$repo/use_my_zsh.sh" -t amber -y

# A relative path reaches sudo as a full one, since sudo would look a bare
# name up in its own PATH and not find it
rel_record="$tmp/rel_args"
(cd -- "$repo" && PATH="$fakebin:$PATH" SUDO_RECORD="$rel_record" "$BASH" funcupdate.sh >/dev/null 2>&1) || true
if [ -f "$rel_record" ] && [ "$(sed -n 3p "$rel_record")" = "$repo/funcupdate.sh" ]; then
    printf 'ok   bash funcupdate.sh hands sudo the full path\n'
    pass=$((pass + 1))
else
    printf 'FAIL bash funcupdate.sh: sudo got %s\n' "$(sed -n 3p "$rel_record" 2>/dev/null || printf 'nothing')"
    fail=$((fail + 1))
fi

# -u needs no root, so funcupdate must not ask for it. A fake git that fails
# stops the run at the clone, before it touches anything.
nogit="$tmp/nogit"
mkdir -p -- "$nogit" "$tmp/home"
printf '#!/bin/sh\nexit 1\n' >"$nogit/git"
chmod 755 -- "$nogit/git"
rm -f -- "$record"
PATH="$nogit:$fakebin:$PATH" SUDO_RECORD="$record" HOME="$tmp/home" "$BASH" "$repo/funcupdate.sh" -u >/dev/null 2>&1 || true
if [ ! -f "$record" ]; then
    printf 'ok   funcupdate -u does not call sudo\n'
    pass=$((pass + 1))
else
    printf 'FAIL funcupdate -u called sudo\n'
    fail=$((fail + 1))
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
