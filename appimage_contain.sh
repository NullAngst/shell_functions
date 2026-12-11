#!/usr/bin/env bash
#
# AppImageContain - run AppImages (games, mostly) in a bubblewrap sandbox
# that sees one folder of yours and nothing else, plus the screen, sound,
# GPU, and for the gaming profile, controllers.
#
# COMMANDS: AppImageContain
#
# Usage:
#   AppImageContain                          menu: run, add, edit or remove
#   AppImageContain FILE DIR [-p gaming|app] [-g] [-a] [-n NAME] [-N] [-X] [-m]
#                                            make a container
#   AppImageContain -l                       list containers
#   AppImageContain -r NAME [-- ARGS]        run one, ARGS go to the app
#   AppImageContain -e NAME [KEY=VALUE...]   show or change settings
#   AppImageContain -u NAME FILE             swap in a new AppImage, files kept
#   AppImageContain -s NAME                  open a shell inside the sandbox
#   AppImageContain -d NAME                  remove a container
#
# DIR becomes the app's home folder. The unpacked AppImage lives in
# DIR/.appimage_contain/app and is mounted at /opt/app inside.

# Strict mode and exit would leak into the calling shell, so refuse to be sourced.
(return 0 2>/dev/null) && { printf 'AppImageContain: run this as a command, do not source it\n' >&2; return 1; }

set -euo pipefail

prog=AppImageContain

# Every path and fixed value lives here and nowhere else.
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/appimage_contain"
REG_DIR="$CONF_DIR/containers"
APPS_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
DESKTOP_PREFIX=appimage_contain_
META=.appimage_contain
APP_MOUNT=/opt/app
SANDBOX_PATH=/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin
SETTINGS="profile net x11 menu"

# Paths being written that should go if the script dies halfway
partial=""
partial_work=""

# The loaded container (reg_read fills these) and the bwrap argument list
c_name="" c_dir="" c_profile="" c_net="" c_x11="" c_menu=""
bw=()
names=()
picked=""

usage() {
    printf 'Usage:\n'
    printf '  %s                          menu: run, add, edit or remove\n' "$prog"
    printf '  %s FILE DIR [options]       make a container in DIR from FILE\n' "$prog"
    printf '  %s -l                       list containers\n' "$prog"
    printf '  %s -r NAME [-- ARGS]        run one, ARGS go to the app\n' "$prog"
    printf '  %s -e NAME [KEY=VALUE...]   show or change settings\n' "$prog"
    printf '  %s -u NAME FILE             swap in a new AppImage, files kept\n' "$prog"
    printf '  %s -s NAME                  open a shell inside the sandbox\n' "$prog"
    printf '  %s -d NAME                  remove a container\n' "$prog"
    printf '\nOptions when making one:\n'
    printf '  -p gaming|app   profile, default app. gaming adds controllers\n'
    printf '  -g / -a         same as -p gaming / -p app\n'
    printf '  -n NAME         name it, default is the folder name\n'
    printf '  -N              no network\n'
    printf '  -X              no X11, Wayland only\n'
    printf '  -m              add it to the applications menu\n'
    printf '\nSettings for -e: profile=gaming|app net=on|off x11=on|off menu=on|off\n'
    printf '\nDIR becomes the app'"'"'s home folder, and it sees nothing else of yours.\n'
    printf 'Put files the app needs (a disc image, mods) in DIR.\n'
}

die() {
    printf '%s: %s\n' "$prog" "$*" >&2
    exit 1
}

warn() {
    printf '%s: %s\n' "$prog" "$*" >&2
}

check_deps() {
    local c missing=()
    for c in bwrap od tr sed head readlink dirname id mkdir mv rm cp chmod find; do
        command -v "$c" >/dev/null 2>&1 || missing+=("$c")
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        die "missing required commands: ${missing[*]}"
    fi
}

# shellcheck disable=SC2317,SC2329  # called by trap
cleanup() {
    if [ -n "$partial" ]; then
        remove_tree "$partial"
    fi
    if [ -n "$partial_work" ]; then
        remove_tree "$partial_work"
    fi
    return 0
}

# ---------------------------------------------------------------- paths

abs_dir() {
    (cd -- "$1" && pwd -P)
}

abs_file() {
    local d
    d="$(abs_dir "$(dirname -- "$1")")" || return 1
    printf '%s/%s\n' "${d%/}" "${1##*/}"
}

expand_tilde() {
    case "$1" in
        \~) printf '%s\n' "$HOME" ;;
        \~/*) printf '%s/%s\n' "$HOME" "${1#\~/}" ;;
        *) printf '%s\n' "$1" ;;
    esac
}

self_path() {
    local p="$0"
    case "$p" in
        */*) ;;
        *) p="$(command -v -- "$p")" ;;
    esac
    abs_file "$p"
}

# True when DIR is /, $HOME, or a folder that holds $HOME. Those are never
# a container folder, and never deleted.
unsafe_dir() {
    local home
    home="$(abs_dir "$HOME")"
    case "$home/" in
        "${1%/}"/*) return 0 ;;
    esac
    return 1
}

remove_tree() {
    local t="$1"
    if [ -z "$t" ] || unsafe_dir "$t"; then
        die "refusing to delete \"$t\""
    fi
    if [ ! -e "$t" ] && [ ! -L "$t" ]; then
        return 0
    fi
    # An AppImage can carry folders with no write bit, which rm -rf can't empty
    find "$t" -type d ! -perm -u+w -exec chmod u+w {} + 2>/dev/null || true
    rm -rf -- "$t"
}

# ---------------------------------------------------------------- registry

valid_name() {
    case "$1" in
        ''|.*|-*|*[!A-Za-z0-9._-]*) return 1 ;;
    esac
    return 0
}

name_from_dir() {
    local d="${1%/}"
    printf '%s' "${d##*/}" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_'
}

reg_file() {
    printf '%s/%s.conf\n' "$REG_DIR" "$1"
}

norm_value() {
    case "$1" in
        profile)
            case "$2" in
                gaming|game|g) printf 'gaming\n' ;;
                app|generic|a) printf 'app\n' ;;
                *) return 1 ;;
            esac
            ;;
        net|x11|menu)
            case "$2" in
                on|yes|y|1|true) printf 'on\n' ;;
                off|no|n|0|false) printf 'off\n' ;;
                *) return 1 ;;
            esac
            ;;
        *) return 1 ;;
    esac
}

# reg_read NAME: load a container into the c_* variables. Returns 1 when
# there's no such container, 2 when its file is broken.
reg_read() {
    local f key value
    f="$(reg_file "$1")"
    [ -f "$f" ] || return 1
    c_name="$1" c_dir="" c_profile=app c_net=on c_x11=on c_menu=off
    while IFS='=' read -r key value; do
        case "$key" in
            dir) c_dir="$value" ;;
            profile) c_profile="$(norm_value profile "$value")" || return 2 ;;
            net) c_net="$(norm_value net "$value")" || return 2 ;;
            x11) c_x11="$(norm_value x11 "$value")" || return 2 ;;
            menu) c_menu="$(norm_value menu "$value")" || return 2 ;;
        esac
    done <"$f"
    case "$c_dir" in
        /*) return 0 ;;
    esac
    return 2
}

load_or_die() {
    local rc=0
    reg_read "$1" || rc=$?
    case "$rc" in
        0) ;;
        1) die "no container called \"$1\". $prog -l lists them" ;;
        *) die "$(reg_file "$1") has a bad line. Fix it by hand or remove the container" ;;
    esac
}

reg_write() {
    local f
    f="$(reg_file "$c_name")"
    mkdir -p -- "$REG_DIR"
    {
        printf '# %s container. Plain text, safe to edit by hand.\n' "$prog"
        printf 'dir=%s\n' "$c_dir"
        printf 'profile=%s\n' "$c_profile"
        printf 'net=%s\n' "$c_net"
        printf 'x11=%s\n' "$c_x11"
        printf 'menu=%s\n' "$c_menu"
    } >"$f.tmp"
    mv -- "$f.tmp" "$f"
}

load_names() {
    local f
    names=()
    for f in "$REG_DIR"/*.conf; do
        [ -f "$f" ] || continue
        f="${f##*/}"
        names+=("${f%.conf}")
    done
}

# ---------------------------------------------------------------- unpacking

# le_int FILE OFFSET SIZE: the little-endian unsigned number at OFFSET
le_int() {
    local bytes=() i v=0
    read -r -a bytes < <(LC_ALL=C od -An -v -t u1 -j "$2" -N "$3" "$1") || true
    [ "${#bytes[@]}" -eq "$3" ] || return 1
    for (( i = $3 - 1; i >= 0; i-- )); do
        v=$(( v * 256 + bytes[i] ))
    done
    printf '%s\n' "$v"
}

# The squashfs image starts right after the ELF runtime's section headers,
# which is how the AppImage runtime finds it too.
squashfs_offset() {
    local f="$1" magic shoff entsize num off
    magic="$(LC_ALL=C od -An -v -t x1 -N 6 "$f" | tr -d ' \n')"
    case "$magic" in
        7f454c460201)
            shoff="$(le_int "$f" 40 8)" || return 1
            entsize="$(le_int "$f" 58 2)" || return 1
            num="$(le_int "$f" 60 2)" || return 1
            ;;
        7f454c460101)
            shoff="$(le_int "$f" 32 4)" || return 1
            entsize="$(le_int "$f" 46 2)" || return 1
            num="$(le_int "$f" 48 2)" || return 1
            ;;
        *) return 1 ;;
    esac
    off=$(( shoff + entsize * num ))
    [ "$(LC_ALL=C od -An -v -t x1 -j "$off" -N 4 "$f" | tr -d ' \n')" = 68737173 ] || return 1
    printf '%s\n' "$off"
}

# /usr and /etc read-only, plus /bin, /lib and friends however this distro
# has them: symlinks into /usr on merged-usr systems, real folders elsewhere
add_base_fs() {
    local d t
    bw+=(--ro-bind /usr /usr --ro-bind /etc /etc)
    for d in bin sbin lib lib32 lib64 libx32; do
        if [ -L "/$d" ]; then
            t="$(readlink "/$d")"
            bw+=(--symlink "$t" "/$d")
        elif [ -d "/$d" ]; then
            bw+=(--ro-bind "/$d" "/$d")
        fi
    done
}

has_apprun() {
    [ -e "$1/AppRun" ] || [ -L "$1/AppRun" ]
}

# The fallback: run the AppImage's own --appimage-extract, in a sandbox that
# sees a scratch folder and nothing else, with no network
self_extract() {
    local file="$1" dest="$2" work
    work="${dest%/*}/.extract"
    remove_tree "$work"
    mkdir -p -- "$work"
    partial_work="$work"
    cp -- "$file" "$work/image.AppImage"
    chmod 700 "$work/image.AppImage"
    bw=(--clearenv --setenv PATH "$SANDBOX_PATH" --setenv HOME "$work"
        --unshare-all --die-with-parent --new-session)
    add_base_fs
    bw+=(--proc /proc --dev /dev --tmpfs /tmp --bind "$work" "$work" --chdir "$work")
    if ! bwrap "${bw[@]}" "$work/image.AppImage" --appimage-extract >/dev/null; then
        die "the AppImage's own extractor failed. Older AppImages need libfuse2 even to unpack. Installing squashfs (for unsquashfs) gets around that"
    fi
    [ -d "$work/squashfs-root" ] || die "the AppImage's extractor made no squashfs-root folder"
    mv -- "$work/squashfs-root" "$dest"
    remove_tree "$work"
    partial_work=""
}

# extract_appimage FILE DEST: unpack FILE into DEST, which must not exist yet
extract_appimage() {
    local file="$1" dest="$2" off=""
    partial="$dest"
    if command -v unsquashfs >/dev/null 2>&1; then
        if off="$(squashfs_offset "$file")"; then
            printf 'Unpacking with unsquashfs. Nothing from the AppImage runs.\n'
            if ! unsquashfs -no-progress -no-xattrs -o "$off" -d "$dest" "$file" >/dev/null; then
                warn "unsquashfs failed, trying the AppImage's own extractor in a sandbox"
                remove_tree "$dest"
                off=""
            fi
        else
            warn "no squashfs image found, using the AppImage's own extractor in a sandbox with no network"
        fi
    else
        warn "unsquashfs isn't installed (package squashfs or squashfs-tools), so the AppImage's own extractor runs instead, in a sandbox with no network"
    fi
    if [ -z "$off" ]; then
        self_extract "$file" "$dest"
    fi
    has_apprun "$dest" || die "no AppRun in the unpacked AppImage, so it isn't a normal AppImage"
    partial=""
}

make_machine_id() {
    tr -d '-' </proc/sys/kernel/random/uuid >"$1/machine-id"
}

# desktop_key APPDIR KEY: KEY= from the app's own .desktop file
desktop_key() {
    local f
    for f in "$1"/*.desktop; do
        [ -f "$f" ] || continue
        sed -n "s/^$2=//p" "$f" | head -n 1
        return 0
    done
}

# The icon is copied from inside a sandbox that sees only the app's folder,
# so an icon symlinked at one of your files copies nothing.
copy_icon() {
    local app="$1" meta="$2" icon ext src="" src_ext=png
    rm -f -- "$meta/icon.png" "$meta/icon.svg" "$meta/icon.xpm"
    icon="$(desktop_key "$app" Icon)"
    case "$icon" in
        */*) icon="" ;;
    esac
    if [ -n "$icon" ]; then
        for ext in png svg xpm; do
            if [ -e "$app/$icon.$ext" ] || [ -L "$app/$icon.$ext" ]; then
                src="$icon.$ext" src_ext="$ext"
                break
            fi
        done
    fi
    [ -n "$src" ] || src=.DirIcon
    bw=(--clearenv --setenv PATH "$SANDBOX_PATH" --unshare-all --die-with-parent)
    add_base_fs
    bw+=(--proc /proc --dev /dev --ro-bind "$app" /app --bind "$meta" /out)
    bwrap "${bw[@]}" cp -- "/app/$src" "/out/icon.$src_ext" 2>/dev/null || true
}

# ---------------------------------------------------------------- menu entries

desktop_path() {
    printf '%s/%s%s.desktop\n' "$APPS_DIR" "$DESKTOP_PREFIX" "$1"
}

write_desktop() {
    local self display icon="" ext category=Utility
    self="$(self_path)"
    case "$self" in
        *[\"\`\$\\%]*)
            warn "can't write a menu entry, the path to $prog has characters a .desktop file can't hold: $self"
            return 0
            ;;
    esac
    display="$(desktop_key "$c_dir/$META/app" Name)"
    [ -n "$display" ] || display="$c_name"
    for ext in png svg xpm; do
        if [ -f "$c_dir/$META/icon.$ext" ]; then
            icon="$c_dir/$META/icon.$ext"
            break
        fi
    done
    if [ "$c_profile" = gaming ]; then
        category=Game
    fi
    mkdir -p -- "$APPS_DIR"
    {
        printf '[Desktop Entry]\n'
        printf 'Type=Application\n'
        printf 'Name=%s\n' "$display"
        printf 'Comment=Sandboxed by %s as %s\n' "$prog" "$c_name"
        printf 'Exec="%s" -r %s\n' "$self" "$c_name"
        if [ -n "$icon" ]; then
            printf 'Icon=%s\n' "$icon"
        fi
        printf 'Terminal=false\n'
        printf 'Categories=%s;\n' "$category"
    } >"$(desktop_path "$c_name")"
}

remove_desktop() {
    rm -f -- "$(desktop_path "$c_name")"
}

# ---------------------------------------------------------------- the sandbox

# DNS: /etc/resolv.conf is often a symlink into /run (netconfig on openSUSE,
# systemd-resolved, NetworkManager). /run is empty inside, so bind its target.
add_dns() {
    local t base=/etc
    [ -L /etc/resolv.conf ] || return 0
    t="$(readlink /etc/resolv.conf)"
    case "$t" in
        /*) ;;
        *)
            while :; do
                case "$t" in
                    ../*) t="${t#../}" base="${base%/*}" ;;
                    ./*) t="${t#./}" ;;
                    *) break ;;
                esac
            done
            t="$base/$t"
            ;;
    esac
    bw+=(--ro-bind-try "$t" "$t")
}

# build_sandbox run|shell: fill bw for the loaded container
build_sandbox() {
    local mode="$1" rt wl xauth n var user
    rt="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    user="$(id -un 2>/dev/null)" || user="${USER:-user}"

    # --clearenv has to come first: bwrap applies the env options in order
    bw=(--clearenv
        --setenv HOME "$HOME" --setenv USER "$user" --setenv LOGNAME "$user"
        --setenv PATH "$SANDBOX_PATH" --setenv XDG_RUNTIME_DIR "$rt"
        --setenv APPDIR "$APP_MOUNT" --setenv ARGV0 "$c_name" --setenv OWD "$HOME")
    for var in LANG LANGUAGE TZ TERM COLORTERM XDG_SESSION_TYPE XDG_CURRENT_DESKTOP \
               XDG_SESSION_DESKTOP XCURSOR_THEME XCURSOR_SIZE; do
        if [ -n "${!var:-}" ]; then
            bw+=(--setenv "$var" "${!var}")
        fi
    done
    while IFS= read -r var; do
        case "$var" in
            LC_*|SDL_*) bw+=(--setenv "$var" "${!var}") ;;
        esac
    done < <(compgen -e)

    bw+=(--unshare-all --die-with-parent)
    # --new-session stops the app from typing into your terminal (TIOCSTI).
    # The shell leaves it off, since an interactive shell needs the terminal.
    if [ "$mode" = run ]; then
        bw+=(--new-session)
    fi
    if [ "$c_net" = on ]; then
        bw+=(--share-net)
    fi

    add_base_fs
    bw+=(--ro-bind /sys /sys --proc /proc --dev /dev --tmpfs /dev/shm
         --tmpfs /tmp --tmpfs /run
         --dir /var --tmpfs /var/tmp
         --ro-bind-try /var/cache/fontconfig /var/cache/fontconfig
         --perms 0700 --dir "$rt"
         --bind "$c_dir" "$HOME"
         --bind "$c_dir/$META/app" "$APP_MOUNT"
         --chdir "$HOME")

    # A machine-id of its own, so the app can't fingerprint this PC with yours
    bw+=(--dir /var/lib/dbus --ro-bind "$c_dir/$META/machine-id" /var/lib/dbus/machine-id)
    if [ -e /etc/machine-id ]; then
        bw+=(--ro-bind "$c_dir/$META/machine-id" /etc/machine-id)
    fi

    if [ "$c_net" = on ]; then
        add_dns
    fi

    # GPU
    if [ -d /dev/dri ]; then
        bw+=(--dev-bind /dev/dri /dev/dri)
    fi
    for n in /dev/nvidia*; do
        if [ -e "$n" ]; then
            bw+=(--dev-bind "$n" "$n")
        fi
    done

    # Wayland
    if [ -n "${WAYLAND_DISPLAY:-}" ]; then
        case "$WAYLAND_DISPLAY" in
            /*) wl="$WAYLAND_DISPLAY" ;;
            *) wl="$rt/$WAYLAND_DISPLAY" ;;
        esac
        if [ -S "$wl" ]; then
            bw+=(--ro-bind "$wl" "$rt/wayland-0" --setenv WAYLAND_DISPLAY wayland-0)
        fi
    fi

    # X11 (XWayland on a Wayland desktop). Any X11 client can read the input
    # and screen of other X11 windows, which is why x11=off exists.
    if [ "$c_x11" = on ] && [ -n "${DISPLAY:-}" ]; then
        if [ -d /tmp/.X11-unix ]; then
            bw+=(--ro-bind /tmp/.X11-unix /tmp/.X11-unix)
        fi
        bw+=(--setenv DISPLAY "$DISPLAY")
        xauth="${XAUTHORITY:-$HOME/.Xauthority}"
        if [ -f "$xauth" ]; then
            bw+=(--ro-bind "$xauth" "$rt/Xauthority" --setenv XAUTHORITY "$rt/Xauthority")
        fi
    fi

    # Sound. Either socket also lets the app record from the microphone.
    if [ -S "$rt/pipewire-0" ]; then
        bw+=(--ro-bind "$rt/pipewire-0" "$rt/pipewire-0")
    fi
    if [ -S "$rt/pulse/native" ]; then
        bw+=(--ro-bind "$rt/pulse/native" "$rt/pulse/native")
    fi

    # Controllers. /dev/input only gives what your user can already open,
    # which is joysticks and gamepads, not keyboards. hidraw is for gyro,
    # touchpads and rumble on DualShock, DualSense and Switch pads.
    if [ "$c_profile" = gaming ]; then
        if [ -d /dev/input ]; then
            bw+=(--dev-bind /dev/input /dev/input)
        fi
        for n in /dev/hidraw*; do
            if [ -c "$n" ]; then
                bw+=(--dev-bind "$n" "$n")
            fi
        done
        bw+=(--ro-bind-try /run/udev /run/udev)
    fi
}

check_container() {
    [ -d "$c_dir" ] || die "the folder for $c_name is gone: $c_dir"
    has_apprun "$c_dir/$META/app" || die "$c_name has no unpacked app in $c_dir/$META/app. Swap one in with: $prog -u $c_name FILE"
    if [ ! -s "$c_dir/$META/machine-id" ]; then
        make_machine_id "$c_dir/$META"
    fi
}

# ---------------------------------------------------------------- commands

cmd_create() {
    local file="$1" dir="$2" name="$3"
    c_profile="$4" c_net="$5" c_x11="$6" c_menu="$7"

    [ -f "$file" ] || die "\"$file\" is not a file"
    file="$(abs_file "$file")"
    case "$dir" in
        *'
'*) die "folder names with a newline in them aren't supported" ;;
    esac
    mkdir -p -- "$dir"
    dir="$(abs_dir "$dir")"
    if unsafe_dir "$dir"; then
        die "give it a folder of its own, not \"$dir\""
    fi
    if [ -z "$name" ]; then
        name="$(name_from_dir "$dir")"
    fi
    valid_name "$name" || die "\"$name\" can't be a name (letters, digits, . _ - and not starting with . or -). Pick one with -n"
    if [ -e "$(reg_file "$name")" ]; then
        die "a container called $name already exists. Remove it, or pick another name with -n"
    fi
    if [ -e "$dir/$META/app" ] || [ -L "$dir/$META/app" ]; then
        die "$dir already holds a container. To put a new version in it, use $prog -u NAME FILE"
    fi

    mkdir -p -- "$dir/$META"
    if [ ! -s "$dir/$META/machine-id" ]; then
        make_machine_id "$dir/$META"
    fi
    extract_appimage "$file" "$dir/$META/app"
    copy_icon "$dir/$META/app" "$dir/$META"

    c_name="$name" c_dir="$dir"
    reg_write
    if [ "$c_menu" = on ]; then
        write_desktop
    fi

    printf 'Made %s in %s (profile %s, network %s)\n' "$c_name" "$c_dir" "$c_profile" "$c_net"
    printf 'That folder is its home. It sees nothing else of yours, so put anything it needs in there.\n'
    printf 'Run it with: %s -r %s   (or %s for the menu)\n' "$prog" "$c_name" "$prog"
}

cmd_list() {
    local i=0 n state rc
    load_names
    if [ "${#names[@]}" -eq 0 ]; then
        printf 'No containers yet. Make one with: %s FILE.AppImage DIR [-p gaming]\n' "$prog"
        return 0
    fi
    printf '  %-3s %-24s %-7s %-8s %-4s %s\n' '#' NAME PROFILE NETWORK X11 FOLDER
    for n in "${names[@]}"; do
        i=$((i + 1))
        rc=0
        reg_read "$n" || rc=$?
        if [ "$rc" -ne 0 ]; then
            printf '  %-3s %-24s (broken file: %s)\n' "$i" "$n" "$(reg_file "$n")"
            continue
        fi
        state=""
        if [ ! -d "$c_dir" ]; then
            state="  (folder missing)"
        fi
        printf '  %-3s %-24s %-7s %-8s %-4s %s%s\n' "$i" "$n" "$c_profile" "$c_net" "$c_x11" "$c_dir" "$state"
    done
}

cmd_run() {
    local name="$1"
    shift
    load_or_die "$name"
    check_container
    build_sandbox run
    exec bwrap "${bw[@]}" "$APP_MOUNT/AppRun" "$@"
}

cmd_shell() {
    local ps1
    load_or_die "$1"
    check_container
    build_sandbox shell
    command -v bash >/dev/null 2>&1 || die "bash isn't installed"
    ps1="[$c_name] "'\w \$ '
    printf 'Shell inside %s. The app is in %s, exit to leave.\n' "$c_name" "$APP_MOUNT"
    exec bwrap "${bw[@]}" --setenv PS1 "$ps1" bash --norc -i
}

show_settings() {
    printf '%s (%s)\n' "$c_name" "$c_dir"
    printf '  profile=%s\n  net=%s\n  x11=%s\n  menu=%s\n' "$c_profile" "$c_net" "$c_x11" "$c_menu"
}

change_setting() {
    local key="$1" value
    value="$(norm_value "$key" "$2")" || {
        case "$key" in
            profile) die "profile is gaming or app, not \"$2\"" ;;
            net|x11|menu) die "$key is on or off, not \"$2\"" ;;
            *) die "no setting called \"$key\". Settings: $SETTINGS" ;;
        esac
    }
    case "$key" in
        profile) c_profile="$value" ;;
        net) c_net="$value" ;;
        x11) c_x11="$value" ;;
        menu) c_menu="$value" ;;
    esac
}

save_container() {
    reg_write
    if [ "$c_menu" = on ]; then
        write_desktop
    else
        remove_desktop
    fi
}

cmd_edit() {
    local name="$1" pair
    shift
    load_or_die "$name"
    if [ "$#" -eq 0 ]; then
        if [ -t 0 ]; then
            menu_edit "$name"
        else
            show_settings
        fi
        return 0
    fi
    for pair in "$@"; do
        case "$pair" in
            *=*) change_setting "${pair%%=*}" "${pair#*=}" ;;
            *) die "settings go as KEY=VALUE, like net=off, not \"$pair\"" ;;
        esac
    done
    save_container
    show_settings
}

cmd_update() {
    local name="$1" file="$2" meta
    load_or_die "$name"
    [ -f "$file" ] || die "\"$file\" is not a file"
    [ -d "$c_dir" ] || die "the folder for $c_name is gone: $c_dir"
    file="$(abs_file "$file")"
    meta="$c_dir/$META"
    mkdir -p -- "$meta"
    remove_tree "$meta/app.new"
    extract_appimage "$file" "$meta/app.new"
    remove_tree "$meta/app.old"
    if [ -e "$meta/app" ]; then
        mv -- "$meta/app" "$meta/app.old"
    fi
    mv -- "$meta/app.new" "$meta/app"
    remove_tree "$meta/app.old"
    copy_icon "$meta/app" "$meta"
    if [ "$c_menu" = on ]; then
        write_desktop
    fi
    printf 'Updated %s. Everything else in %s was left alone.\n' "$c_name" "$c_dir"
}

cmd_delete() {
    local name="$1" ans="" wipe=0
    load_or_die "$name"
    if [ -d "$c_dir" ] && [ -t 0 ]; then
        printf 'Also delete %s and everything in it, saves included? [y/N] ' "$c_dir"
        read -r ans || ans=""
        case "$ans" in
            y|Y|yes|YES) wipe=1 ;;
        esac
    fi
    if [ "$wipe" -eq 1 ]; then
        if unsafe_dir "$c_dir" || [ ! -d "$c_dir/$META" ]; then
            die "$c_dir doesn't look like a container folder, so it stays. Delete it by hand if you mean to"
        fi
    fi
    remove_desktop
    rm -f -- "$(reg_file "$name")"
    printf 'Removed %s from the list and the applications menu.\n' "$name"
    if [ "$wipe" -eq 1 ]; then
        remove_tree "$c_dir"
        printf 'Deleted %s\n' "$c_dir"
    elif [ -d "$c_dir" ]; then
        printf 'Kept %s\n' "$c_dir"
    fi
}

# ---------------------------------------------------------------- interactive menu

# run_action CMD...: run one menu action in a subshell, so a failure (or the
# exec that starts an app) drops back to the menu instead of ending it.
# set -e is switched off around the subshell rather than using ||, because
# bash ignores set -e for everything inside a subshell tested with ||.
run_action() {
    set +e
    (set -e; trap cleanup EXIT; "$@")
    set -e
    return 0
}

ask() {
    local a=""
    printf '%s' "$1" >&2
    read -r a || a=""
    printf '%s\n' "$a"
}

# pick NUMBER|NAME: set picked to a container name from the last listing
pick() {
    local p="$1"
    p="${p#"${p%%[! ]*}"}"
    p="${p%"${p##*[! ]}"}"
    case "$p" in
        '') printf 'Which one? Add its number, like d2.\n' >&2; return 1 ;;
        *[!0-9]*)
            if [ -f "$(reg_file "$p")" ]; then
                picked="$p"
                return 0
            fi
            ;;
        *)
            if [ "$p" -ge 1 ] && [ "$p" -le "${#names[@]}" ]; then
                picked="${names[$((p - 1))]}"
                return 0
            fi
            ;;
    esac
    printf 'No container "%s".\n' "$p" >&2
    return 1
}

menu_add() {
    local file dir name profile=app net=on menu=off ans
    file="$(expand_tilde "$(ask 'AppImage file: ')")"
    [ -n "$file" ] || return 0
    dir="$(expand_tilde "$(ask 'Folder for it (the only one it will see): ')")"
    [ -n "$dir" ] || return 0
    ans="$(ask 'Profile: g = gaming (controllers), a = app [a]: ')"
    case "$ans" in
        g*|G*) profile=gaming ;;
    esac
    ans="$(ask 'Allow network? [Y/n]: ')"
    case "$ans" in
        n*|N*) net=off ;;
    esac
    ans="$(ask 'Add it to the applications menu? [y/N]: ')"
    case "$ans" in
        y*|Y*) menu=on ;;
    esac
    name="$(ask "Name [$(name_from_dir "$dir")]: ")"
    cmd_create "$file" "$dir" "$name" "$profile" "$net" on "$menu"
}

menu_edit() {
    local ans file
    load_or_die "$1"
    while :; do
        printf '\nEditing %s (%s)\n' "$c_name" "$c_dir"
        printf '  1) Profile     %s\n' "$c_profile"
        printf '  2) Network     %s\n' "$c_net"
        printf '  3) X11         %s\n' "$c_x11"
        printf '  4) Menu entry  %s\n' "$c_menu"
        printf '  5) Swap in a new AppImage\n'
        printf '  6) Open a shell inside it\n'
        printf '  b) Back\n'
        ans="$(ask '> ')"
        case "$ans" in
            1) if [ "$c_profile" = gaming ]; then change_setting profile app; else change_setting profile gaming; fi; save_container ;;
            2) if [ "$c_net" = on ]; then change_setting net off; else change_setting net on; fi; save_container ;;
            3) if [ "$c_x11" = on ]; then change_setting x11 off; else change_setting x11 on; fi; save_container ;;
            4) if [ "$c_menu" = on ]; then change_setting menu off; else change_setting menu on; fi; save_container ;;
            5)
                file="$(expand_tilde "$(ask 'New AppImage file: ')")"
                if [ -n "$file" ]; then
                    run_action cmd_update "$c_name" "$file"
                fi
                ;;
            6) run_action cmd_shell "$c_name" ;;
            b|B|q|Q|'') return 0 ;;
            *) printf 'Pick 1 to 6, or b.\n' ;;
        esac
    done
}

cmd_menu() {
    local ans
    if [ ! -t 0 ]; then
        cmd_list
        return 0
    fi
    while :; do
        printf '\n'
        cmd_list
        printf '\n  NUMBER run   a add   e NUMBER edit   d NUMBER remove   q quit\n'
        ans="$(ask '> ')"
        case "$ans" in
            q|Q|'') return 0 ;;
            a|A) run_action menu_add ;;
            [eE]*) if pick "${ans#?}"; then run_action menu_edit "$picked"; fi ;;
            [dD]*) if pick "${ans#?}"; then run_action cmd_delete "$picked"; fi ;;
            [rR]*) if pick "${ans#?}"; then run_action cmd_run "$picked"; fi ;;
            *) if pick "$ans"; then run_action cmd_run "$picked"; fi ;;
        esac
    done
}

# ---------------------------------------------------------------- main

main() {
    local mode="" target="" profile="" name="" net=on x11=on menu=off make_opts=0
    local opt prev args=()

    set_mode() {
        if [ -n "$mode" ]; then
            die "use only one of -l -r -e -u -s -d at a time"
        fi
        mode="$1"
    }

    # getopts stops at the first plain argument, and the usage puts FILE DIR
    # before the options, so options and plain arguments are taken in turns
    while [ "$#" -gt 0 ]; do
        OPTIND=1
        while getopts ':p:agn:NXmlr:e:u:s:d:h-:' opt; do
            case "$opt" in
                p) profile="$(norm_value profile "$OPTARG")" || die "profile is gaming or app, not \"$OPTARG\""; make_opts=1 ;;
                a) profile=app; make_opts=1 ;;
                g) profile=gaming; make_opts=1 ;;
                n) name="$OPTARG"; make_opts=1 ;;
                N) net=off; make_opts=1 ;;
                X) x11=off; make_opts=1 ;;
                m) menu=on; make_opts=1 ;;
                l) set_mode list ;;
                r) set_mode run; target="$OPTARG" ;;
                e) set_mode edit; target="$OPTARG" ;;
                u) set_mode update; target="$OPTARG" ;;
                s) set_mode shell; target="$OPTARG" ;;
                d) set_mode delete; target="$OPTARG" ;;
                h) usage; exit 0 ;;
                -)
                    case "$OPTARG" in
                        help) usage; exit 0 ;;
                        *) die "unknown option --$OPTARG (options for the app itself go after --)" ;;
                    esac
                    ;;
                :) die "-$OPTARG needs a value" ;;
                *) die "unknown option -$OPTARG (options for the app itself go after --)" ;;
            esac
        done
        prev=$((OPTIND - 1))
        if [ "$prev" -gt 0 ] && [ "${!prev}" = "--" ]; then
            shift "$prev"
            args+=("$@")
            break
        fi
        shift "$prev"
        if [ "$#" -gt 0 ]; then
            args+=("$1")
            shift
        fi
    done

    if [ "$make_opts" -eq 1 ] && [ -n "$mode" ]; then
        die "-p -g -a -n -N -X -m are for making a container. To change one, use -e NAME net=off and so on"
    fi

    check_deps
    trap cleanup EXIT

    case "$mode" in
        '')
            case "${#args[@]}" in
                0)
                    [ "$make_opts" -eq 0 ] || die "making a container needs FILE and DIR"
                    cmd_menu
                    ;;
                2) cmd_create "${args[0]}" "${args[1]}" "$name" "${profile:-app}" "$net" "$x11" "$menu" ;;
                *) usage >&2; exit 1 ;;
            esac
            ;;
        list)
            [ "${#args[@]}" -eq 0 ] || die "-l takes nothing else"
            cmd_list
            ;;
        run) cmd_run "$target" "${args[@]}" ;;
        edit) cmd_edit "$target" "${args[@]}" ;;
        update)
            [ "${#args[@]}" -eq 1 ] || die "usage: $prog -u NAME FILE"
            cmd_update "$target" "${args[0]}"
            ;;
        shell)
            [ "${#args[@]}" -eq 0 ] || die "-s takes only a name"
            cmd_shell "$target"
            ;;
        delete)
            [ "${#args[@]}" -eq 0 ] || die "-d takes only a name"
            cmd_delete "$target"
            ;;
    esac
}

main "$@"
