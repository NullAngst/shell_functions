#!/usr/bin/env bash
#
# Tests for the smaller commands, each run the way you would run it: cleandir,
# vcp, vmv, scrmgr, shredfile, shredfolder, moveav, sort_by_type, decode,
# ffile, file_encrypt, folder_encrypt, unpack, 2flac and funcupdate -u.
#
# Most of these are for bugs that lost or exposed something once, so the
# checks are about what's left on disk afterward.
#
# A part whose tools are missing is skipped, unless ST_REQUIRE=1 (CI sets
# that). Nothing here touches your real files: HOME, the gpg home and the
# screen folder all point into a temp folder.
#
# Run it from anywhere: bash tests/small_tools_test.sh

set -euo pipefail
unset CDPATH

here="$(cd -- "$(dirname -- "$0")" && pwd -P)"
repo="$(cd -- "$here/.." && pwd -P)"

work="$(mktemp -d "${TMPDIR:-/tmp}/small_tools_test.XXXXXX")"
work="$(cd -- "$work" && pwd -P)"
finish() {
    if command -v gpgconf >/dev/null 2>&1; then
        gpgconf --kill all >/dev/null 2>&1 || true
    fi
    find "$work" -type d ! -perm -u+w -exec chmod u+w {} + 2>/dev/null || true
    rm -rf -- "$work"
}
trap finish EXIT

export HOME="$work/home"
# Short, since gpg puts sockets in there and socket paths have a length limit
export GNUPGHOME="$work/gpg"
export SCREENDIR="$work/screen"
unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME
mkdir -p -- "$HOME" "$GNUPGHOME" "$SCREENDIR" "$work/bin"
chmod 700 "$GNUPGHOME" "$SCREENDIR"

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
# fails DESC CMD...: CMD has to fail
fails() {
    local d="$1"; shift
    if "$@" >/dev/null 2>&1; then bad "$d (it succeeded)"; else ok "$d"; fi
}
# says DESC TEXT PATTERN: TEXT has to match the glob PATTERN
says() {
    # Unquoted on purpose: $3 is a pattern
    # shellcheck disable=SC2254
    case "$2" in
        $3) ok "$1" ;;
        *) bad "$1: got \"$2\"" ;;
    esac
}
# needs PART CMD...: true when every CMD is there
needs() {
    local part="$1" c missing=()
    shift
    for c in "$@"; do
        command -v "$c" >/dev/null 2>&1 || missing+=("$c")
    done
    if [ "${#missing[@]}" -eq 0 ]; then
        printf '\n## %s\n' "$part"
        return 0
    fi
    if [ "${ST_REQUIRE:-0}" = 1 ]; then
        bad "$part needs ${missing[*]}"
    else
        printf '\nskip  %s: needs %s\n' "$part" "${missing[*]}"
    fi
    return 1
}
# fresh NAME: an empty folder, and step into it
fresh() {
    mkdir -p -- "$work/$1"
    cd -- "$work/$1" || exit 1
}
# mode FILE: its permissions, like -rw-------
mode() {
    # One known file, and stat has no portable flags for this
    # shellcheck disable=SC2012
    ls -ld -- "$1" | cut -c1-10
}

if needs cleandir git; then
    fresh cleandir
    mkdir -p a/b/c d
    printf 'x' >d/file
    passes "-r runs" bash "$repo/cleandir.sh" -r .
    passes "-r removes nested empty folders" test ! -e a
    passes "a folder with a file in it stays" test -f d/file

    git init -q repo
    git -C repo -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -q --allow-empty -m x
    # Packed refs leave .git/refs empty, and git needs that folder to exist
    git -C repo pack-refs --all
    mkdir repo/empty
    bash "$repo/cleandir.sh" -r . >/dev/null
    passes "-r leaves a git repo working" git -C repo status
    passes "-r still cleans next to .git" test ! -e repo/empty

    mkdir -p real/empty
    ln -s real link
    bash "$repo/cleandir.sh" link >/dev/null
    passes "a symlink to a folder is followed" test ! -e real/empty
fi

if needs "vcp and vmv" rsync; then
    fresh rsync
    mkdir out
    printf 'song' >'Intro: Live.flac'
    passes "vcp copies a file with a colon in its name" bash "$repo/vcp.sh" 'Intro: Live.flac' out
    same "and it arrives" "$(cat 'out/Intro: Live.flac' 2>/dev/null)" song
    rm -f -- 'out/Intro: Live.flac'
    passes "vmv moves one" bash "$repo/vmv.sh" 'Intro: Live.flac' out
    passes "and the source is gone" test ! -e 'Intro: Live.flac'

    printf 'keep' >only.txt
    fails "vmv FILE . in its own folder is refused" bash "$repo/vmv.sh" only.txt .
    same "and the file is still there" "$(cat only.txt 2>/dev/null)" keep
    mkdir dir
    printf 'keep' >dir/file
    fails "vmv DIR . in its own folder is refused" bash "$repo/vmv.sh" dir .
    fails "vmv DIR/ DIR is refused" bash "$repo/vmv.sh" dir/ dir
    same "and what's in it is still there" "$(cat dir/file 2>/dev/null)" keep

    mkdir -p src/sub
    printf 'a' >src/sub/a
    passes "vmv DIR DEST works" bash "$repo/vmv.sh" src out
    passes "the file moved" test -f out/src/sub/a
    passes "the emptied source folder is gone" test ! -e src
fi

if needs scrmgr screen; then
    fresh scrmgr
    screen -dmS webserver sleep 300
    screen -dmS twin sleep 300
    screen -dmS twin sleep 300
    sleep 1
    fails "kill web doesn't match webserver" bash "$repo/scrmgr.sh" kill web
    says "webserver still runs" "$(bash "$repo/scrmgr.sh" list)" '*.webserver*'
    fails "kill refuses a name two sessions share" bash "$repo/scrmgr.sh" kill twin
    passes "kill webserver works" bash "$repo/scrmgr.sh" kill webserver
    sleep 1
    case "$(bash "$repo/scrmgr.sh" list)" in
        *.webserver*) bad "webserver is gone" ;;
        *) ok "webserver is gone" ;;
    esac
    while IFS=$'\t' read -r id _; do
        case "$id" in
            [0-9]*.twin) passes "kill takes the PID.NAME from the list" bash "$repo/scrmgr.sh" kill "$id" ;;
        esac
    done < <(LC_ALL=C screen -list || true)
fi

if needs "shredfile and shredfolder" shred; then
    fresh shred
    mkdir -p keep/inner
    printf 'keep' >keep/file
    # Every "y" here would shred the folder if the refusal didn't work, and
    # all of it is inside the temp folder
    yes_to() { printf 'y\n' | bash "$repo/shredfolder.sh" "$1"; }
    cd keep/inner
    fails "shredfolder refuses .." yes_to ..
    fails "shredfolder refuses ../../keep" yes_to ../../keep
    fails "shredfolder refuses ./" yes_to ./
    cd ../..
    fails "shredfolder refuses your home" yes_to "$HOME"
    fails "shredfolder refuses the folder holding your home" yes_to "$work"
    ln -s keep link
    fails "shredfolder refuses link//" yes_to link//
    same "nothing was touched" "$(cat keep/file)" keep
    # Answered with no, in case the refusal is broken
    says "shredfolder refuses ///" "$(printf 'n\n' | bash "$repo/shredfolder.sh" /// 2>&1 || true)" '*refusing*'

    mkdir snap1 snap2
    printf 'data' >snap1/f
    ln snap1/f snap2/f
    says "shredfolder warns about hard links" "$(printf 'n\n' | bash "$repo/shredfolder.sh" snap1 2>&1)" '*1 file(s)*hard links*'
    says "shredfile warns about hard links" "$(printf 'n\n' | bash "$repo/shredfile.sh" snap1/f 2>&1)" '*hard links*'
    rm -rf -- snap2
    says "no warning without them" "$(printf 'n\n' | bash "$repo/shredfile.sh" snap1/f 2>&1)" 'Shred file*'
    passes "shredfolder works on a normal folder" yes_to snap1
    passes "and the folder is gone" test ! -e snap1
fi

if needs "moveav and sort_by_type" file find; then
    fresh sorters
    mkdir -p here/pics there/pics code
    : >here/pics/a.jpg
    : >there/pics/b.jpg
    cd here
    CDPATH="$work/sorters/there" bash "$repo/moveav.sh" pics >/dev/null
    CDPATH="$work/sorters/there" bash "$repo/sort_by_type.sh" -l pics >/dev/null
    cd ..
    passes "an exported CDPATH doesn't send moveav to another folder" test -f there/pics/b.jpg
    passes "the right folder got sorted" test ! -e here/pics/a.jpg

    printf 'export const a: number = 1;\n' >code/app.ts
    bash "$repo/moveav.sh" code >/dev/null
    passes "moveav leaves TypeScript alone" test -f code/app.ts
    bash "$repo/sort_by_type.sh" -l code >/dev/null
    passes "sort_by_type puts TypeScript in Text" test -f code/Text/ts/app.ts
    passes "sort_by_type -d 08 works" bash "$repo/sort_by_type.sh" -n -d 08 code
fi

if needs decode base64 base32 sed; then
    fresh decode
    # line LABEL INPUT: one line of decode's output, without the label
    line() { bash "$repo/decode.sh" -- "$2" 2>&1 | sed -n "s/^$1 Decode: //p"; }
    same "base64" "$(line Base64 SGVsbG8=)" Hello
    same "URL: %41%2B+x" "$(line URL '%41%2B+x')" 'A+ x'
    same "URL: a lone % stays" "$(line URL '100% sure')" '100% sure'
    same "URL: a backslash stays" "$(line URL 'a\x41%42')" 'a\x41B'
    same "hex over two lines" "$(line Hexadecimal $'4865\n6c6c6f')" Hello
    same "HTML" "$(line 'HTML Entity' '&lt;&#65;&amp;lt;')" '<A&lt;'
    if command -v script >/dev/null 2>&1; then
        # wpszMW0= is U+009B followed by 31m, a color change where a terminal
        # honors it
        # shellcheck disable=SC2016  # $REPO is for the shell inside to expand
        out="$(REPO="$repo" script -qec 'bash "$REPO/decode.sh" wpszMW0=' /dev/null </dev/null | LC_ALL=C sed -n 's/^Base64 Decode: //p' | tr -d '\r')"
        same "on a terminal, U+009B shows as a dot" "$out" .31m
    fi
fi

if needs ffile file python3; then
    fresh ffile
    printf 'data data data\n' >sus
    for m in collections math; do
        printf 'open("ran", "w").close()\n' >"$m.py"
    done
    bash "$repo/ffile.sh" sus >/dev/null 2>&1 || true
    passes "a planted collections.py doesn't run" test ! -e ran
    rm -f -- collections.py math.py
    says "entropy still works" "$(bash "$repo/ffile.sh" sus 2>/dev/null)" '*ENTROPY*'
    printf 'dash\n' >-
    says "a file called - is read, not stdin" "$(bash "$repo/ffile.sh" -- - </dev/null 2>/dev/null)" "*$(cksum <-)*"
fi

if needs "file_encrypt and folder_encrypt" gpg tar gzip; then
    fresh crypt
    # gpg with the passphrase filled in, in front of the real one on PATH
    cat >"$work/bin/gpg" <<EOF
#!/usr/bin/env bash
exec "$(command -v gpg)" --batch --pinentry-mode loopback --passphrase test "\$@"
EOF
    chmod 755 "$work/bin/gpg"
    # crypt SCRIPT ARGS...: run it with that gpg, answering no to every question
    crypt() {
        local s="$1"; shift
        PATH="$work/bin:$PATH" bash "$repo/$s" "$@" </dev/null
    }

    printf 'secret' >plain
    passes "file_encrypt works" crypt file_encrypt.sh plain
    rm -f -- plain
    passes "file_encrypt -D works" crypt file_encrypt.sh -D plain.gpg
    same "and gives the file back" "$(cat plain)" secret
    same "readable only by you" "$(mode plain)" -rw-------
    ln -s plain alias
    says "a symlink isn't called deleted" \
        "$(printf 'y\n' | PATH="$work/bin:$PATH" bash "$repo/file_encrypt.sh" alias 2>/dev/null)" '*is a symlink*'
    passes "and the real file is still there" test -f plain
    printf 'x' >target
    ln -s "$work/crypt/elsewhere" target.gpg
    fails "an output name that is a dangling symlink is refused" crypt file_encrypt.sh target
    passes "and nothing was written through it" test ! -e elsewhere

    # In the C locale tar lists the accent as \303\251, which used to get past
    # the check for something already being there
    mkdir 'caf'$'\303\251'
    printf 'old' >'caf'$'\303\251/f'
    LC_ALL=C passes "folder_encrypt works" crypt folder_encrypt.sh 'caf'$'\303\251'
    printf 'edited' >'caf'$'\303\251/f'
    LC_ALL=C fails "folder_encrypt -D won't extract over a folder" crypt folder_encrypt.sh -D 'caf'$'\303\251.tar.gz.gpg'
    same "and the folder keeps its files" "$(cat 'caf'$'\303\251/f')" edited
    rm -rf -- 'caf'$'\303\251'
    passes "with the folder out of the way it does" crypt folder_encrypt.sh -D 'caf'$'\303\251.tar.gz.gpg'
    same "and gives the files back" "$(cat 'caf'$'\303\251/f')" old

    mkdir ro
    printf 'x' >ro/f
    chmod 555 ro
    passes "a read-only folder encrypts" crypt folder_encrypt.sh ro
    chmod 755 ro
    rm -rf -- ro
    passes "and comes back" crypt folder_encrypt.sh -D ro.tar.gz.gpg
    same "still read-only" "$(mode ro)" dr-xr-xr-x

    printf 'not a tarball' >junk.tar.gz
    PATH="$work/bin:$PATH" gpg --symmetric -o junk.tar.gz.gpg junk.tar.gz 2>/dev/null
    fails "an archive that won't extract fails" crypt folder_encrypt.sh -D junk.tar.gz.gpg
    same "no temp folder is left behind" "$(find . -name '.folder_encrypt*' | wc -l | tr -d ' ')" 0
fi

if needs unpack tar gzip; then
    fresh unpack
    mkdir -p box
    # What an archive can bring along: a link "x" and a file "x.gz"
    ln -s ../planted box/x
    printf 'payload' | gzip -c >box/x.gz
    bash "$repo/unpack.sh" box >/dev/null 2>&1 || true
    passes "decompressing doesn't write through a dangling symlink" test ! -e planted
    same "the file goes next to it" "$(cat box/x_1 2>/dev/null)" payload

    printf 'hi' >f
    tar -cf './Live: 1999.tar' f
    passes "a colon in the name works" bash "$repo/unpack.sh" 'Live: 1999.tar'
    passes "and it unpacked" test -f 'Live: 1999/f'

    mkdir -p nest/deep
    printf 'inner' >inner.txt
    tar -czf nest/deep/inner.tar.gz inner.txt
    tar -czf outer.tgz nest
    passes "archives inside archives" bash "$repo/unpack.sh" outer.tgz
    same "come out too" "$(cat outer/nest/deep/inner/inner.txt 2>/dev/null)" inner
fi

if needs 2flac ffmpeg; then
    fresh audio
    mkdir in slow
    ln -s "$repo/audio_convert_functions.sh" 2flac
    ffmpeg -v error -f lavfi -i "sine=d=2" -y in/1.wav
    cp in/1.wav in/2.wav
    # A slow stand-in for ffmpeg, so the kill always lands in the middle of
    # the first file
    cat >slow/ffmpeg <<'EOF'
#!/usr/bin/env bash
printf 'half' >"${@: -1}"
sleep 3
EOF
    chmod 755 slow/ffmpeg
    PATH="$PWD/slow:$PATH" bash 2flac in >/dev/null 2>&1 &
    pid=$!
    sleep 1
    passes "the stand-in is writing the first file" test -f in/converted/1.flac
    kill "$pid"
    rc=0
    wait "$pid" || rc=$?
    passes "a stopped run exits with an error" test "$rc" -ne 0
    # The one being written went with it, and the next was never started
    same "and leaves no half-written file" "$(find in -name '*.flac' | wc -l | tr -d ' ')" 0
    passes "a full run works" bash 2flac in
    same "and writes both files" "$(find in/converted -name '*.flac' -size +1 | wc -l | tr -d ' ')" 2
fi

if needs "funcupdate -u" git; then
    fresh funcupdate
    # "git clone URL DIR" copies this repo instead
    cat >"$work/bin/git" <<EOF
#!/usr/bin/env bash
mkdir -p -- "\${@: -1}" && cp -- "$repo"/*.sh "$repo/zshrc" "$repo/bashrc" "\${@: -1}"/
EOF
    chmod 755 "$work/bin/git"
    lib="$HOME/.local/lib/shell_functions"
    (umask 077 && PATH="$work/bin:$PATH" bash "$repo/funcupdate.sh" -u >/dev/null 2>&1) || true
    passes "it installs a command" test -x "$HOME/.local/bin/vmv"
    passes "and the names from a COMMANDS line" test -x "$HOME/.local/bin/2mp3"
    same "others can read it with a 077 umask" "$(mode "$lib") $(mode "$lib/vmv.sh") $(mode "$lib/zshrc")" "drwxr-xr-x -rwxr-xr-x -rw-r--r--"
    same "no staging folder is left" "$(find "$lib" -name '.new.*' | wc -l | tr -d ' ')" 0

    # A cp that fails partway, like on a full disk, for the staging copy only
    cat >"$work/bin/cp" <<EOF
#!/usr/bin/env bash
case "\${@: -1}" in
    *.new.*) exit 1 ;;
esac
exec "$(command -v cp)" "\$@"
EOF
    chmod 755 "$work/bin/cp"
    PATH="$work/bin:$PATH" fails "a failed copy fails the update" bash "$repo/funcupdate.sh" -u
    passes "and the old install still works" test -x "$HOME/.local/bin/funcupdate"
    rm -f -- "$work/bin/cp" "$work/bin/git"
fi

printf '\n%s passed, %s failed\n' "$pass" "$failed"
[ "$failed" -eq 0 ]
