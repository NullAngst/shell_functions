#!/usr/bin/env bash
#
# Tests the sudo wrapper in bashrc and zshrc. On distros whose sudo
# secure_path leaves out /usr/local/bin and ~/.local/bin, "sudo system_update"
# says "command not found", so the wrapper hands sudo the full path when the
# command is one of these scripts, and leaves everything else alone.
#
# A fake install (symlinks into a lib/shell_functions folder) and a fake sudo
# that writes down its arguments stand in for the real ones. Nothing here
# needs or gets root. The zsh half is skipped when zsh isn't installed.
#
# Run it from anywhere: bash tests/sudo_wrapper_test.sh

set -euo pipefail

here="$(cd -- "$(dirname -- "$0")" && pwd -P)"
repo="$(cd -- "$here/.." && pwd -P)"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/sudo_wrapper_test.XXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT

home="$tmp/home"
sysbin="$tmp/usr/local/bin"
syslib="$tmp/usr/local/lib/shell_functions"
fakebin="$tmp/fakebin"
mkdir -p -- "$home/.local/bin" "$home/.local/lib/shell_functions" "$sysbin" "$syslib" "$fakebin"

# A system-wide command, a per-user command, and a stranger in the same folder
printf '#!/bin/sh\n' >"$syslib/system_update.sh"
printf '#!/bin/sh\n' >"$home/.local/lib/shell_functions/ufw_tui.sh"
chmod 755 -- "$syslib/system_update.sh" "$home/.local/lib/shell_functions/ufw_tui.sh"
ln -s -- "$syslib/system_update.sh" "$sysbin/system_update"
ln -s -- "$home/.local/lib/shell_functions/ufw_tui.sh" "$home/.local/bin/ufw_tui"
printf '#!/bin/sh\n' >"$sysbin/someone_elses_tool"
chmod 755 -- "$sysbin/someone_elses_tool"

cat >"$fakebin/sudo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SUDO_RECORD"
EOF
chmod 755 -- "$fakebin/sudo"

cp -- "$repo/bashrc" "$home/.bashrc"
cp -- "$repo/zshrc" "$home/.zshrc"

pass=0
fail=0

# expect SHELL_NAME "COMMAND LINE" "WHAT SUDO SHOULD GET"
expect() {
    local sh="$1" line="$2" want="$3" record="$tmp/record" got
    rm -f -- "$record"
    case "$sh" in
        bash) HOME="$home" PATH="$fakebin:$sysbin:/usr/bin:/bin" SUDO_RECORD="$record" \
                bash -i -c "$line" >/dev/null 2>&1 </dev/null || true ;;
        zsh) HOME="$home" ZDOTDIR="$home" PATH="$fakebin:$sysbin:/usr/bin:/bin" SUDO_RECORD="$record" \
                zsh -i -c "$line" >/dev/null 2>&1 </dev/null || true ;;
    esac
    got="$(cat -- "$record" 2>/dev/null || printf 'sudo was never called')"
    if [ "$got" = "$want" ]; then
        printf 'ok   %s: %s\n' "$sh" "$line"
        pass=$((pass + 1))
    else
        printf 'FAIL %s: %s\n  want: %s\n  got:  %s\n' "$sh" "$line" "$want" "$got"
        fail=$((fail + 1))
    fi
}

shells=(bash)
if command -v zsh >/dev/null 2>&1; then
    shells+=(zsh)
else
    printf 'skip zsh: not installed\n'
fi

for sh in "${shells[@]}"; do
    expect "$sh" "sudo system_update -l" "$sysbin/system_update -l"
    expect "$sh" "sudo ufw_tui" "$home/.local/bin/ufw_tui"
    expect "$sh" "sudo someone_elses_tool --flag" "someone_elses_tool --flag"
    expect "$sh" "sudo -u nobody system_update" "-u nobody system_update"
    expect "$sh" "sudo ./system_update" "./system_update"
    expect "$sh" "sudo not_a_command x" "not_a_command x"
    expect "$sh" "sudo" ""
done

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
