#!/usr/bin/env bash
#
# Tests for scripts that can't be run start to finish here: pw_manager and
# ripcd are interactive (and ripcd needs a disc), use_my_zsh and system_update
# need root. Their functions are pulled out of the scripts and called on their
# own, with stand-ins for whatever would touch the system. The prompts from
# bashrc and zshrc are checked here too.
#
# Nothing here needs root or touches your real files. Parts whose tools are
# missing (gpg, python3, zsh, git) are skipped.
#
# Run it from anywhere: bash tests/functions_test.sh

set -euo pipefail
unset CDPATH

here="$(cd -- "$(dirname -- "$0")" && pwd -P)"
repo="$(cd -- "$here/.." && pwd -P)"

work="$(mktemp -d "${TMPDIR:-/tmp}/functions_test.XXXXXX")"
work="$(cd -- "$work" && pwd -P)"
finish() {
    if command -v gpgconf >/dev/null 2>&1; then
        gpgconf --kill all >/dev/null 2>&1 || true
    fi
    rm -rf -- "$work"
}
trap finish EXIT

export HOME="$work/home"
export GNUPGHOME="$work/gpg"
unset XDG_CONFIG_HOME XDG_CACHE_HOME
mkdir -p -- "$HOME" "$GNUPGHOME"
chmod 700 "$GNUPGHOME"

pass=0
failed=0
ok() { pass=$((pass + 1)); printf 'ok    %s\n' "$1"; }
bad() { failed=$((failed + 1)); printf 'FAIL  %s\n' "$1" >&2; }
# same DESC GOT WANT
same() {
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got \"$2\", wanted \"$3\""; fi
}

# grab SCRIPT FUNCTION...: print those functions as they are in the script
grab() {
    local script="$repo/$1" f
    shift
    for f in "$@"; do
        sed -n -e "/^$f() {.*}\$/p" -e "/^$f() {\$/,/^}/p" "$script"
    done
}

# run FILE: run a test snippet in a bash of its own, in strict mode like the
# scripts, and print its output
run() {
    (cd -- "$work" && bash -euo pipefail "$1" 2>&1) || printf '(exit %s)' "$?"
}

# ---------------------------------------------------------------- pw_manager
printf '## pw_manager\n'
# The whole script minus the check for being sourced and the call to main
sed -e '/^(return 0 2>/d' -e 's/^main "\$@"$//' "$repo/pw_manager.sh" >"$work/pw_lib.sh"

cat >"$work/t1.sh" <<'EOF'
. ./pw_lib.sh
trap - EXIT
SECURE_TMP="$(mktemp -d "$PWD/tmp.XXXXXX")"
printf 'Zeta\n\nann\np\n\n' >"$SECURE_TMP/1.txt"
printf 'alpha\n\nBob\np\n\n' >"$SECURE_TMP/2.txt"
printf '\n\nnobody\np\n\n' >"$SECURE_TMP/3.txt"
load_entries
filter_entries
printf '%s|' "${DISPLAY_TITLES[@]}"
SEARCH_QUERY=BOB
filter_entries
printf '%s:%s:%s' "${#DISPLAY_ENTRIES[@]}" "${DISPLAY_TITLES[0]}" "${DISPLAY_ENTRIES[0]##*/}"
EOF
same "the list is sorted, and searching ignores case" "$(run t1.sh)" "|alpha|Zeta|1:alpha:2.txt"

cat >"$work/t2.sh" <<'EOF'
. ./pw_lib.sh
trap - EXIT
clean_text $'a\tb\e[31m\302\2331mc\nd'
[ "$CLEAN" = $'a b[31m1mc\nd' ] && printf 'clean'
EOF
same "escape bytes, U+009B included, are taken out" "$(run t2.sh)" clean

cat >"$work/t3.sh" <<'EOF'
. ./pw_lib.sh
trap - EXIT
# A live process kill -0 may not signal looks dead to kill. PID 1 is one,
# except for root, so the stand-in makes it so for everyone.
kill() { return 1; }
mkdir v.gpg.lock
printf '1\n' >v.gpg.lock/pid
if acquire_vault_lock v.gpg; then printf 'taken'; else printf 'kept'; fi
printf '999999999\n' >v.gpg.lock/pid
if acquire_vault_lock v.gpg; then printf ' stale-taken'; else printf ' stale-kept'; fi
EOF
if [ -d /proc/1 ]; then
    same "another user's lock is left alone, a dead one is taken" "$(run t3.sh)" "kept stale-taken"
fi

if command -v gpg >/dev/null 2>&1; then
    cat >"$work/t4.sh" <<'EOF'
. ./pw_lib.sh
trap - EXIT
prompt_vault_passwords() { MASTER_PWD_1=test CURRENT_VAULT_TYPE=1; }
clear_screen() { :; }
sleep() { :; }
mkdir -p synced
MASTER_PWD_1=test
init_secure_env
encrypt_vault "$PWD/synced/v.gpg" 1 || printf 'no vault '
wipe_secure_tmp
ln -s synced/v.gpg v2.gpg
# In place of the menu: add an entry and save, like Ctrl+S does
vault_tui() {
    printf 'title\n\nuser\npw\n\n' >"$SECURE_TMP/1.txt"
    encrypt_vault "$CURRENT_VAULT" 1 || printf 'save failed '
}
open_vault "$PWD/v2.gpg" >/dev/null
[ -L v2.gpg ] && printf 'still a link, '
MASTER_PWD_1=test
decrypt_vault "$PWD/synced/v.gpg" 1 && [ -f "$SECURE_TMP/1.txt" ] && printf 'saved where it points'
wipe_secure_tmp
EOF
    same "saving a vault opened through a symlink" "$(run t4.sh)" "still a link, saved where it points"
fi

if command -v python3 >/dev/null 2>&1; then
    cat >"$work/t5.sh" <<'EOF'
. ./pw_lib.sh
trap - EXIT
mkdir -p in out planted
printf 'name,login_uri,login_username,login_password,notes\nSite,https://x,me, pw ,"two\nlines"\n' >in/i.csv
for m in csv re glob datetime; do printf 'open("ran", "w").close()\n' >"planted/$m.py"; done
cd planted
printf '%s ' "$(csv_import_entries ../in/i.csv ../out)"
printf '%s ' "$(csv_export_entries ../out ../in/o.csv bitwarden)"
[ -e ran ] && printf 'PLANTED CODE RAN'
grep -c 'login,Site,' ../in/o.csv
EOF
    same "CSV import and export ignore Python files in the current folder" "$(run t5.sh)" "OK:1:0 OK:1 1"
fi

# ---------------------------------------------------------------- ripcd
printf '\n## ripcd\n'
grab ripcd.sh byte_len safe_filename no_leading_dots is_picture read_number cue_text >"$work/ripcd_lib.sh"
# expect_rip DESC CODE WANT
expect_rip() {
    printf '. ./ripcd_lib.sh\n%s\n' "$2" >"$work/r.sh"
    same "$1" "$(run r.sh)" "$3"
}
# Each of these is a line of bash for the snippet, not for this script
# shellcheck disable=SC2016
{
    expect_rip "slashes and colons go" 'safe_filename "AC/DC: Live?"' "AC_DC_ Live"
    expect_rip "a name of only bad characters still gets one" 'safe_filename "???"' "_"
    expect_rip ".. can't be a folder name" 'no_leading_dots ".."' "_"
    expect_rip "leading dots don't hide a folder" 'no_leading_dots "...And You"' "And You"
    expect_rip "long names are cut to fit" 'n="$(printf "%0300d" 0)"; s="$(safe_filename "$n")"; printf "%s" "${#s}"' 200
    expect_rip "never in the middle of a character" 'export LC_ALL=C.UTF-8; n="x"; while [ "${#n}" -lt 150 ]; do n="$n$(printf "\303\251")"; done; safe_filename "$n" 100 | wc -c | tr -d " "' 99
    expect_rip "an error page isn't a picture" 'printf "<html>" >p; is_picture p || printf no' no
    expect_rip "a JPEG is" 'printf "\377\330\377\340" >p; is_picture p && printf yes' yes
    expect_rip "08 is a number" 'printf "%s" "$(( $(printf "08\n" | read_number "" 1 12 1) - 1 ))"' 7
    expect_rip "quotes in a CUE title" 'cue_text "Say \"hi\""' "Say 'hi'"
}

# ---------------------------------------------------------------- use_my_zsh
printf '\n## use_my_zsh\n'
{
    printf 'ZSH_PATH=/usr/bin/zsh TMP_DIR=.\n'
    printf 'say() { :; }\nok() { :; }\nwarn() { printf "warned: %%s" "$*"; }\n'
    grab use_my_zsh.sh register_shell install_rc | sed "s,/etc/shells,$work/shells,g"
} >"$work/zsh_lib.sh"
printf '/bin/sh\n/bin/bash' >"$work/shells"
printf '. ./zsh_lib.sh\nregister_shell\nregister_shell\n' >"$work/z1.sh"
run z1.sh >/dev/null
same "a missing newline in /etc/shells doesn't join two lines" "$(paste -s -d, "$work/shells")" "/bin/sh,/bin/bash,/usr/bin/zsh"

cat >"$work/z2.sh" <<'EOF'
. ./zsh_lib.sh
mkdir -p acct
passwd_field() { printf '%s/acct' "$PWD"; }
# Records who does the writing, then does it
as_user() { printf '%s ' "$1" >>who; shift; "$@"; }
printf 'new\n' >zshrc
printf 'old\n' >acct/.zshrc
install_rc someone >/dev/null
printf '%s%s, backup %s' "$(cat who)" "$(cat acct/.zshrc)" "$(cat acct/.zshrc.bak-*)"
EOF
same "the zshrc is written as its owner, not as root" "$(run z2.sh)" "someone new, backup old"

# ---------------------------------------------------------------- system_update
printf '\n## system_update\n'
{
    printf 'log_section() { :; }\nlog() { :; }\ntry_cmd() { return 1; }\nrun_cmd() { "$@" || true; }\n'
    grab system_update.sh update_flatpak
} >"$work/upd_lib.sh"
cat >"$work/u1.sh" <<'EOF'
. ./upd_lib.sh
mkdir -p u1/.local/share/flatpak u2/.local/share/flatpak
getent() { printf 'one:x:1001:1::%s:/bin/bash\ntwo:x:1002:1::%s:/bin/bash\n' "$PWD/u1" "$PWD/u2"; }
# A tool that reads its stdin to the end
as_user() { printf '%s ' "$1"; cat >/dev/null; }
update_flatpak </dev/null
EOF
same "every user's Flatpaks get updated" "$(run u1.sh)" "one two "

# ---------------------------------------------------------------- prompts
if command -v git >/dev/null 2>&1; then
    printf '\n## prompts\n'
    cp -- "$repo/bashrc" "$HOME/.bashrc"
    cp -- "$repo/zshrc" "$HOME/.zshrc"
    git init -q "$work/new"
    git -C "$work/new" symbolic-ref HEAD refs/heads/trunk
    git init -q "$work/odd"
    git -C "$work/odd" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -q --allow-empty -m x
    # $(touch ran) in a branch name must stay text, and % must not be a color
    # shellcheck disable=SC2016
    odd='a%F{red}$(touch${IFS}ran)'
    git -C "$work/odd" checkout -q -b "$odd"

    # shellcheck disable=SC2016  # for the interactive shell to expand
    show='_prompt_build; printf "%s" "${PS1@P}"'
    out="$(cd "$work/new" && bash -i -c "$show" 2>/dev/null </dev/null)" || true
    case "$out" in
        *trunk*) ok "bash shows the branch of a repo with no commits" ;;
        *) bad "bash shows the branch of a repo with no commits" ;;
    esac
    out="$(cd "$work/odd" && bash -i -c "$show" 2>/dev/null </dev/null)" || true
    case "$out" in
        *"$odd"*) ok "bash prints an odd branch name as it is" ;;
        *) bad "bash prints an odd branch name as it is" ;;
    esac
    if command -v zsh >/dev/null 2>&1; then
        # shellcheck disable=SC2016  # for the interactive shell to expand
        out="$(cd "$work/odd" && ZDOTDIR="$HOME" zsh -i -c '_prompt_precmd; print -P -- "$PROMPT"' 2>/dev/null </dev/null)" || true
        case "$out" in
            *"$odd"*) ok "zsh prints an odd branch name as it is" ;;
            *) bad "zsh prints an odd branch name as it is" ;;
        esac
    fi
    if [ -e "$work/odd/ran" ]; then bad "nothing in a branch name runs"; else ok "nothing in a branch name runs"; fi
fi

printf '\n%s passed, %s failed\n' "$pass" "$failed"
[ "$failed" -eq 0 ]
