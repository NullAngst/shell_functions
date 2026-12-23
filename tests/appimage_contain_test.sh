#!/usr/bin/env bash
#
# Tests for appimage_contain.sh (AppImageContain).
#
# The first half tests the parts that need nothing special: reading ELF
# headers, names, settings, the folder-safety check, the settings file.
# The second half makes a fake AppImage and runs it in real sandboxes. That
# needs bwrap, mksquashfs, unsquashfs and working user namespaces, and it's
# skipped when they're missing, unless AIC_REQUIRE_SANDBOX=1 (CI sets that).
# The D-Bus test also needs dbus-daemon, dbus-send and xdg-dbus-proxy.
#
# Nothing here touches your real home folder: HOME and XDG_RUNTIME_DIR point
# into a temp folder for the whole run.
#
# Run it from anywhere: bash tests/appimage_contain_test.sh

set -euo pipefail

here="$(cd -- "$(dirname -- "$0")" && pwd -P)"
script="$here/../appimage_contain.sh"
[ -f "$script" ] || { printf 'no appimage_contain.sh next to tests/\n' >&2; exit 1; }

work="$(mktemp -d "${TMPDIR:-/tmp}/aic_test.XXXXXX")"
work="$(cd -- "$work" && pwd -P)"
bus_pid=""

finish() {
    if [ -n "$bus_pid" ]; then
        kill "$bus_pid" 2>/dev/null || true
    fi
    # The fake AppImage carries read-only folders, which rm -rf can't empty
    find "$work" -type d ! -perm -u+w -exec chmod u+w {} + 2>/dev/null || true
    rm -rf -- "$work"
}
trap finish EXIT

export HOME="$work/home"
export XDG_RUNTIME_DIR="$work/run"
unset XDG_CONFIG_HOME XDG_DATA_HOME DBUS_SESSION_BUS_ADDRESS
mkdir -p -- "$HOME" "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"

pass=0
failed=0

ok() {
    pass=$((pass + 1))
    printf 'ok    %s\n' "$1"
}

bad() {
    failed=$((failed + 1))
    printf 'FAIL  %s\n' "$1" >&2
}

# same DESC GOT WANT
same() {
    if [ "$2" = "$3" ]; then
        ok "$1"
    else
        bad "$1: got \"$2\", wanted \"$3\""
    fi
}

# passes DESC CMD...: CMD has to succeed
passes() {
    local d="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        ok "$d"
    else
        bad "$d"
    fi
}

# fails DESC CMD...: CMD has to fail. It runs in a subshell, since the
# script's functions exit on errors.
fails() {
    local d="$1"
    shift
    if ("$@") >/dev/null 2>&1; then
        bad "$d (it succeeded)"
    else
        ok "$d"
    fi
}

# zeros FILE N: a file of N zero bytes
zeros() {
    : >"$1"
    if [ "$2" -gt 0 ]; then
        dd if=/dev/zero of="$1" bs="$2" count=1 2>/dev/null
    fi
}

# poke FILE OFFSET OCTAL...: write bytes at OFFSET without truncating
poke() {
    local f="$1" off="$2" b
    shift 2
    for b in "$@"; do
        printf '%b' "\\0$b" | dd of="$f" bs=1 seek="$off" conv=notrunc 2>/dev/null
        off=$((off + 1))
    done
}

# fake_runtime FILE: a 64-byte, 64-bit ELF header whose section headers
# "end" at byte 64, which is where an AppImage's squashfs image would start
fake_runtime() {
    zeros "$1" 64
    poke "$1" 0 177 105 114 106 002 001 001
    poke "$1" 40 100    # e_shoff = 64
    poke "$1" 58 100    # e_shentsize = 64, e_shnum stays 0
}

# APPIMAGE_CONTAIN_LIB lets the script be sourced for its functions
# shellcheck source=/dev/null  # a path built at run time, shellcheck checks the script on its own
APPIMAGE_CONTAIN_LIB=1 . "$script"

printf -- '-- unit tests\n'

f="$work/bytes"
printf '\001\002\003\004' >"$f"
same "le_int reads 4 bytes little-endian" "$(le_int "$f" 0 4)" 67305985
same "le_int reads from an offset" "$(le_int "$f" 1 2)" 770
fails "le_int fails past the end of the file" le_int "$f" 2 4

f="$work/elf64"
fake_runtime "$f"
printf 'hsqs' >>"$f"
same "squashfs_offset finds the image after a 64-bit header" "$(squashfs_offset "$f")" 64

f="$work/elf32"
zeros "$f" 92
poke "$f" 0 177 105 114 106 001 001 001
poke "$f" 32 064    # e_shoff = 52
poke "$f" 46 050    # e_shentsize = 40
poke "$f" 48 001    # e_shnum = 1
poke "$f" 92 150 163 161 163
same "squashfs_offset finds the image after a 32-bit header" "$(squashfs_offset "$f")" 92

f="$work/nosquash"
fake_runtime "$f"
printf 'xxxx' >>"$f"
fails "squashfs_offset fails when no squashfs follows" squashfs_offset "$f"
f="$work/bigendian"
fake_runtime "$f"
poke "$f" 5 002
printf 'hsqs' >>"$f"
fails "squashfs_offset refuses big-endian ELF" squashfs_offset "$f"
printf 'not an elf at all' >"$work/text"
fails "squashfs_offset refuses a file that isn't ELF" squashfs_offset "$work/text"

same "name_from_dir takes the last part" "$(name_from_dir /a/Re-Amped2/)" Re-Amped2
same "name_from_dir turns odd characters into _" "$(name_from_dir '/a/Other Game!')" Other_Game_
passes "valid_name takes letters, digits, . _ -" valid_name Re-Amped_2.0
fails "valid_name refuses a leading dot" valid_name .hidden
fails "valid_name refuses a leading dash" valid_name -x
fails "valid_name refuses spaces" valid_name 'a b'
fails "valid_name refuses empty" valid_name ''

passes "valid_env takes KEY=VALUE" valid_env SDL_VIDEODRIVER=wayland
passes "valid_env takes = in the value" valid_env 'OPTS=a=b c'
passes "valid_env takes an empty value" valid_env EMPTY=
fails "valid_env refuses a leading digit" valid_env 1A=x
fails "valid_env refuses a dash in the name" valid_env A-B=x
fails "valid_env refuses no =" valid_env JUSTNAME
fails "valid_env refuses a newline" valid_env "A=x
y"

same "norm_value profile g" "$(norm_value profile g)" gaming
same "norm_value profile app" "$(norm_value profile app)" app
same "norm_value net yes" "$(norm_value net yes)" on
same "norm_value dbus 0" "$(norm_value dbus 0)" off
fails "norm_value refuses net=maybe" norm_value net maybe
fails "norm_value refuses an unknown key" norm_value colour on

passes "unsafe_dir: /" unsafe_dir /
passes "unsafe_dir: a folder holding home" unsafe_dir "$work"
passes "unsafe_dir: home itself" unsafe_dir "$HOME"
passes "unsafe_dir: home with a trailing slash" unsafe_dir "$HOME/"
fails "unsafe_dir: a folder inside home is fine" unsafe_dir "$HOME/Games/x"
fails "unsafe_dir: a folder elsewhere is fine" unsafe_dir /opt

same "link_target ../run/x from /etc" "$(link_target /etc ../run/netconfig/resolv.conf)" /run/netconfig/resolv.conf
same "link_target absolute" "$(link_target /etc /run/systemd/resolve/stub-resolv.conf)" /run/systemd/resolve/stub-resolv.conf
same "link_target plain name" "$(link_target /etc resolv.real)" /etc/resolv.real
same "link_target ./x" "$(link_target /etc ./x)" /etc/x
same "link_target ../../ from deeper" "$(link_target /a/b/c ../../x)" /a/x

mkdir -p -- "$HOME/ISOs"
# A literal ~, the way someone types it into the menu
# shellcheck disable=SC2088
tilde_isos='~/ISOs'
c_name=unit c_shares=() c_envs=() c_args=()
share_add "$tilde_isos"
same "share_add expands ~ and defaults to read-only" "${c_shares[*]}" "ro:$HOME/ISOs"
share_add "$HOME/ISOs/:rw"
same "share_add on the same path replaces it" "${c_shares[*]}" "rw:$HOME/ISOs"
fails "share_add refuses a missing path" share_add "$HOME/nope"
fails "share_add refuses home" share_add "$HOME"
fails "share_add refuses /" share_add /
share_remove "$tilde_isos"
same "share_remove takes it off" "${#c_shares[@]}" 0
fails "share_remove fails on something not shared" share_remove "$HOME/ISOs"

env_add A=1
env_add B=2
env_add A=3
same "env_add replaces a key that's already set" "${c_envs[*]}" "B=2 A=3"
env_remove A
same "env_remove takes the key off" "${c_envs[*]}" "B=2"
fails "env_remove fails on a key that isn't set" env_remove A
fails "env_add refuses a bad name" env_add 'BAD NAME=1'

arg_add --no-sandbox
arg_add 'two words'
same "arg_add keeps each argument whole" "${#c_args[@]}" 2
arg_remove --no-sandbox
same "arg_remove takes it off" "${c_args[*]}" "two words"
fails "arg_add refuses an empty argument" arg_add ''

change_setting share ''
same "share= clears the list" "${#c_shares[@]}" 0
change_setting env ''
same "env= clears the list" "${#c_envs[@]}" 0
fails "share=PATH is refused (it only clears)" change_setting share /x
fails "an unknown setting is refused" change_setting colour on
fails "net=maybe is refused" change_setting net maybe

# reg_write reads these globals
# shellcheck disable=SC2034
c_name=roundtrip c_dir=/x/y c_profile=gaming c_net=off c_x11=on c_dbus=on c_menu=off
c_shares=(ro:/a "rw:/b c") c_envs=("A=1=2" "SPACE=a b") c_args=("--x=y" "two words")
reg_write
c_dir="" c_profile="" c_net="" c_dbus="" c_shares=() c_envs=() c_args=()
reg_read roundtrip
same "settings file keeps dir" "$c_dir" /x/y
same "settings file keeps profile, net, dbus" "$c_profile $c_net $c_dbus" "gaming off on"
same "settings file keeps shares" "${c_shares[1]}" "rw:/b c"
same "settings file keeps env with = and spaces" "${c_envs[0]}|${c_envs[1]}" "A=1=2|SPACE=a b"
same "settings file keeps args whole" "${#c_args[@]}:${c_args[1]}" "2:two words"
printf 'dir=/x\nshare=sideways:/a\n' >"$(reg_file broken)"
rc=0
reg_read broken || rc=$?
same "a bad share line marks the file broken" "$rc" 2
rm -f -- "$(reg_file broken)" "$(reg_file roundtrip)"

# reg_write reads these globals
# shellcheck disable=SC2034
c_name=equals c_dir=/x/y c_shares=() c_envs=(EMPTY= A=b=) c_args=(--mode= plain)
reg_write
c_envs=() c_args=()
rc=0
reg_read equals || rc=$?
same "an empty variable doesn't break the settings file" "$rc" 0
same "a = at the very end survives" "${c_envs[*]} ${c_args[*]}" "EMPTY= A=b= --mode= plain"
printf 'dir=/x\nnet=off' >"$(reg_file equals)"
reg_read equals
same "a last line with no newline counts" "$c_net" off
rm -f -- "$(reg_file equals)"

# pick reads names and sets picked
# shellcheck disable=SC2034
names=(one two three four five six seven eight nine)
picked=""
pick 08
same "pick reads 08 as 8" "$picked" eight

# ---------------------------------------------------------------- sandbox

sandbox_ok=1
for c in bwrap mksquashfs unsquashfs; do
    command -v "$c" >/dev/null 2>&1 || sandbox_ok=0
done
if [ "$sandbox_ok" -eq 1 ] && ! bwrap --ro-bind / / --unshare-all true >/dev/null 2>&1; then
    sandbox_ok=0
fi
if [ "$sandbox_ok" -eq 0 ]; then
    if [ "${AIC_REQUIRE_SANDBOX:-0}" = 1 ]; then
        bad "sandbox tests need bwrap, mksquashfs, unsquashfs and user namespaces"
    else
        printf 'skip  sandbox tests (no bwrap, mksquashfs, unsquashfs or user namespaces)\n'
    fi
else
    printf -- '-- sandbox tests\n'

    # make_appimage OUT VERSION: the fake runtime plus a squashfs whose
    # AppRun reports what it can see, one KEY=VALUE per line
    make_appimage() {
        local out="$1" ver="$2" root="$work/root_$2"
        mkdir -p -- "$root"
        cat >"$root/AppRun" <<EOF
#!/bin/sh
printf 'version=%s\n' '$ver'
printf 'args=%s\n' "\$*"
printf 'home=%s\n' "\$HOME"
if [ -e "\$HOME/private.txt" ]; then printf 'private=seen\n'; else printf 'private=hidden\n'; fi
if [ -e "\$HOME/hello.txt" ]; then printf 'own_file=seen\n'; else printf 'own_file=missing\n'; fi
printf 'share_ro_read=%s\n' "\$(cat "\$SHARE_RO/file" 2>/dev/null)"
if touch "\$SHARE_RO/new" 2>/dev/null; then printf 'share_ro_write=yes\n'; else printf 'share_ro_write=no\n'; fi
if touch "\$SHARE_RW/new" 2>/dev/null; then printf 'share_rw_write=yes\n'; else printf 'share_rw_write=no\n'; fi
printf 'test_var=%s\n' "\$AIC_TEST_VAR"
printf 'leak=%s\n' "\${AIC_LEAK:-}"
printf 'interfaces=%s\n' "\$(tail -n +3 /proc/net/dev | wc -l | tr -d ' ')"
printf 'machine_id=%s\n' "\$(cat /etc/machine-id 2>/dev/null)"
if rm -f "\$HOME/.appimage_contain/machine-id" 2>/dev/null; then printf 'meta_write=yes\n'; else printf 'meta_write=no\n'; fi
if mv "\$HOME/.appimage_contain" "\$HOME/moved" 2>/dev/null; then printf 'meta_move=yes\n'; else printf 'meta_move=no\n'; fi
if touch /opt/app/written 2>/dev/null; then printf 'app_write=yes\n'; else printf 'app_write=no\n'; fi
printf 'bus=%s\n' "\${DBUS_SESSION_BUS_ADDRESS:-}"
if [ -n "\${DBUS_SESSION_BUS_ADDRESS:-}" ] && dbus-send --session --print-reply --dest=org.freedesktop.DBus / org.freedesktop.DBus.ListNames >/dev/null 2>&1; then
    printf 'bus_works=yes\n'
else
    printf 'bus_works=no\n'
fi
EOF
        chmod 755 "$root/AppRun"
        printf '[Desktop Entry]\nType=Application\nName=Fake Game\nIcon=fake\nExec=AppRun\n' >"$root/fake.desktop"
        printf 'not really a png\n' >"$root/fake.png"
        mksquashfs "$root" "$work/image_$ver.sqfs" -noappend -no-progress -all-root >/dev/null
        fake_runtime "$out"
        cat "$work/image_$ver.sqfs" >>"$out"
    }

    # value KEY: one line's value from the last run's output
    value() {
        printf '%s\n' "$out" | sed -n "s/^$1=//p" | head -n 1
    }

    make_appimage "$work/Fake-1.AppImage" 1
    make_appimage "$work/Fake-2.AppImage" 2
    printf 'secret\n' >"$HOME/private.txt"
    mkdir -p -- "$work/share_ro" "$work/share_rw"
    printf 'shared\n' >"$work/share_ro/file"
    game="$HOME/Games/Fake"
    conf="$HOME/.config/appimage_contain/containers/Fake.conf"
    desktop="$HOME/.local/share/applications/appimage_contain_Fake.desktop"

    passes "make a container with -N -m and two shares" \
        bash "$script" "$work/Fake-1.AppImage" "$game" -g -N -m -S "$work/share_ro" -S "$work/share_rw:rw"
    passes "the settings file exists" test -f "$conf"
    passes "the menu entry exists" test -f "$desktop"
    same "the menu entry runs this container" "$(sed -n 's/^Exec=.* -r //p' "$desktop")" Fake
    same "the menu entry takes the app's own name" "$(sed -n 's/^Name=//p' "$desktop")" "Fake Game"
    passes "the icon was copied" test -f "$game/.appimage_contain/icon.png"
    passes "the machine-id was made" test -s "$game/.appimage_contain/machine-id"

    passes "set env and args with -e" \
        bash "$script" -e Fake env+=AIC_TEST_VAR=hello "env+=SHARE_RO=$work/share_ro" \
        "env+=SHARE_RW=$work/share_rw" arg+=--first "arg+=two words"
    printf 'mine\n' >"$game/hello.txt"

    out="$(AIC_LEAK=secret bash "$script" -r Fake -- last </dev/null 2>&1)" || true
    same "the app runs" "$(value version)" 1
    same "saved args come before the ones typed" "$(value args)" "--first two words last"
    same "its home is the same path as yours" "$(value home)" "$HOME"
    same "it can't see the rest of your home" "$(value private)" hidden
    same "it sees files in its own folder" "$(value own_file)" seen
    same "it reads a read-only share" "$(value share_ro_read)" shared
    same "it can't write a read-only share" "$(value share_ro_write)" no
    same "it can write a read-write share" "$(value share_rw_write)" yes
    same "env+= reaches the app" "$(value test_var)" hello
    same "your own environment doesn't leak in" "$(value leak)" ""
    same "net off leaves only loopback" "$(value interfaces)" 1
    same "it gets its own machine-id" "$(value machine_id)" "$(cat "$game/.appimage_contain/machine-id")"
    same "no D-Bus with dbus=off" "$(value bus)" ""
    same "it can't change anything in .appimage_contain" "$(value meta_write)" no
    same "or move it out of the way" "$(value meta_move)" no
    same "it can still write next to its own binary" "$(value app_write)" yes
    passes "a read-write share really changed on disk" test -e "$work/share_rw/new"

    rmdir -- "$work/share_ro_gone" 2>/dev/null || true
    mkdir -p -- "$work/share_ro_gone"
    passes "share a folder that will go away" bash "$script" -e Fake "share+=$work/share_ro_gone"
    rmdir -- "$work/share_ro_gone"
    out="$(bash "$script" -r Fake </dev/null 2>&1)" || true
    same "a missing share is skipped and the app still runs" "$(value version)" 1
    case "$out" in
        *"isn't there, skipping it"*) ok "a missing share gets a warning" ;;
        *) bad "a missing share gets a warning" ;;
    esac
    passes "remove the missing share by its path" bash "$script" -e Fake "share-=$work/share_ro_gone"

    # $HOME is for the shell inside to expand, not this one
    # shellcheck disable=SC2016
    out="$(printf 'printf "inside=%%s\\n" "$HOME"\nexit\n' | bash "$script" -s Fake 2>&1)" || true
    case "$out" in
        *"inside=$HOME"*) ok "-s opens a shell inside" ;;
        *) bad "-s opens a shell inside" ;;
    esac

    # Not an AppImage at all, so nothing can unpack it
    fails "an unpacking that fails is reported" bash "$script" -u Fake "$work/text"
    out="$(bash "$script" -r Fake </dev/null 2>&1)" || true
    same "and leaves the old version in place" "$(value version)" 1

    passes "swap in version 2 with -u" bash "$script" -u Fake "$work/Fake-2.AppImage"
    out="$(bash "$script" -r Fake </dev/null 2>&1)" || true
    same "the new version runs" "$(value version)" 2
    same "files in its folder survive an update" "$(value own_file)" seen

    if command -v dbus-daemon >/dev/null 2>&1 && command -v dbus-send >/dev/null 2>&1 \
        && command -v xdg-dbus-proxy >/dev/null 2>&1; then
        dbus-daemon --session --fork --print-address=3 --print-pid=4 3>"$work/bus.addr" 4>"$work/bus.pid"
        bus_pid="$(cat "$work/bus.pid")"
        DBUS_SESSION_BUS_ADDRESS="$(head -n 1 "$work/bus.addr")"
        export DBUS_SESSION_BUS_ADDRESS
        passes "turn D-Bus on with -e" bash "$script" -e Fake dbus=on
        out="$(bash "$script" -r Fake </dev/null 2>&1)" || true
        same "dbus=on gives a bus at the usual place" "$(value bus)" "unix:path=$XDG_RUNTIME_DIR/bus"
        same "the filtered bus answers" "$(value bus_works)" yes
        sleep 1
        # ps -A -o args= is POSIX, pgrep isn't
        # shellcheck disable=SC2009
        if ps -A -o args= | grep -F -- "$XDG_RUNTIME_DIR/appimage_contain/Fake." | grep -v grep >/dev/null; then
            bad "xdg-dbus-proxy exits when the app does"
        else
            ok "xdg-dbus-proxy exits when the app does"
        fi
        unset DBUS_SESSION_BUS_ADDRESS
    elif [ "${AIC_REQUIRE_SANDBOX:-0}" = 1 ]; then
        bad "the D-Bus test needs dbus-daemon, dbus-send and xdg-dbus-proxy"
    else
        printf 'skip  D-Bus test (no dbus-daemon, dbus-send or xdg-dbus-proxy)\n'
    fi

    # The app can write to its own folder, .appimage_contain included, and
    # bwrap follows symlinks in what it binds. Each of these is something a
    # hostile app could leave behind for its next run.
    # The D-Bus test above may have left dbus=on with no bus to pass through
    passes "turn D-Bus back off" bash "$script" -e Fake dbus=off
    printf 'do not leak\n' >"$HOME/key.txt"
    mid="$game/.appimage_contain/machine-id"
    rm -f -- "$mid"
    ln -s -- "$HOME/key.txt" "$mid"
    out="$(bash "$script" -r Fake </dev/null 2>&1)" || true
    same "a machine-id swapped for a symlink still runs the app" "$(value version)" 2
    case "$(value machine_id)" in
        *"do not leak"*) bad "a symlinked machine-id doesn't show the app the file it points at" ;;
        *) ok "a symlinked machine-id doesn't show the app the file it points at" ;;
    esac
    passes "the machine-id is a plain file again" test -f "$mid" -a ! -L "$mid"
    same "the file it pointed at is untouched" "$(cat "$HOME/key.txt")" "do not leak"

    rm -f -- "$mid"
    ln -s -- "$HOME/new_file" "$mid"
    bash "$script" -r Fake </dev/null >/dev/null 2>&1 || true
    passes "a dangling machine-id symlink doesn't get written through" test ! -e "$HOME/new_file"

    mkdir -p -- "$work/other_app"
    cp -- "$game/.appimage_contain/app/AppRun" "$work/other_app/AppRun"
    mv -- "$game/.appimage_contain/app" "$game/.appimage_contain/app.real"
    ln -s -- "$work/other_app" "$game/.appimage_contain/app"
    fails "it won't run when the app folder is a symlink" bash "$script" -r Fake </dev/null
    rm -f -- "$game/.appimage_contain/app"
    mv -- "$game/.appimage_contain/app.real" "$game/.appimage_contain/app"

    mv -- "$game/.appimage_contain" "$work/meta.real"
    ln -s -- "$work/meta.real" "$game/.appimage_contain"
    fails "it won't run when .appimage_contain is a symlink" bash "$script" -r Fake </dev/null
    fails "-u won't swap through a symlinked .appimage_contain" bash "$script" -u Fake "$work/Fake-2.AppImage"
    passes "and the app behind that symlink is still there" test -x "$work/meta.real/app/AppRun"
    rm -f -- "$game/.appimage_contain"
    mv -- "$work/meta.real" "$game/.appimage_contain"

    mkdir -p -- "$game/mods"
    printf 'shared\n' >"$game/mods/file"
    passes "share a folder inside the container's own folder" bash "$script" -e Fake "share+=$game/mods" "env+=SHARE_RO=$game/mods"
    rm -rf -- "$game/mods"
    mkdir -p -- "$work/elsewhere"
    printf 'do not leak\n' >"$work/elsewhere/file"
    ln -s -- "$work/elsewhere" "$game/mods"
    out="$(bash "$script" -r Fake </dev/null 2>&1)" || true
    same "a share the app swapped for a symlink still runs the app" "$(value version)" 2
    case "$out" in
        *"now leads somewhere else"*) ok "a share swapped for a symlink gets a warning" ;;
        *) bad "a share swapped for a symlink gets a warning" ;;
    esac
    case "$(value share_ro_read)" in
        *"do not leak"*) bad "a share swapped for a symlink doesn't show the app where it points" ;;
        *) ok "a share swapped for a symlink doesn't show the app where it points" ;;
    esac
    passes "remove that share by the path it was saved under" bash "$script" -e Fake "share-=$game/mods" env-=SHARE_RO
    rm -f -- "$game/mods"

    fails "making a second container with the same name fails" \
        bash "$script" "$work/Fake-1.AppImage" "$HOME/Games/Other" -n Fake
    fails "making a container in your home folder fails" \
        bash "$script" "$work/Fake-1.AppImage" "$HOME" -n Homey
    fails "options for making one can't go with -r" bash "$script" -r Fake -N

    passes "remove it with -d" bash "$script" -d Fake </dev/null
    passes "the settings file is gone" test ! -e "$conf"
    passes "the menu entry is gone" test ! -e "$desktop"
    passes "without a yes, the folder stays" test -f "$game/hello.txt"
fi

printf '\n%s passed, %s failed\n' "$pass" "$failed"
[ "$failed" -eq 0 ]
