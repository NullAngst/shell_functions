#!/usr/bin/env bash
#
# Tests for pack, and for the parts of unpack that open what pack makes. Each
# one packs and unpacks real files in a temp folder and compares what comes
# back: contents, permissions, dates, symlinks, hard links and empty folders.
#
# A part whose tools are missing is skipped, unless PK_REQUIRE=1 (CI sets
# that). Anything that asks a question needs a terminal, which "script"
# (util-linux) provides.
#
# Run it from anywhere: bash tests/pack_test.sh

set -euo pipefail
unset CDPATH

here="$(cd -- "$(dirname -- "$0")" && pwd -P)"
repo="$(cd -- "$here/.." && pwd -P)"
pack="$repo/pack.sh"
unpack="$repo/unpack.sh"

work="$(mktemp -d "${TMPDIR:-/tmp}/pack_test.XXXXXX")"
work="$(cd -- "$work" && pwd -P)"
# shellcheck disable=SC2317,SC2329  # called by the trap
finish() {
    if command -v gpgconf >/dev/null 2>&1; then gpgconf --kill all >/dev/null 2>&1 || true; fi
    find "$work" -type d ! -perm -u+w -exec chmod u+w {} + 2>/dev/null || true
    rm -rf -- "$work"
}
trap finish EXIT

export HOME="$work/home" GNUPGHOME="$work/gpg"
mkdir -p -- "$HOME" "$GNUPGHOME" "$work/tmp"
chmod 700 "$GNUPGHOME"
export TMPDIR="$work/tmp"

pass=0
failed=0
ok() { pass=$((pass + 1)); printf 'ok    %s\n' "$1"; }
bad() { failed=$((failed + 1)); printf 'FAIL  %s\n' "$1" >&2; }
# A folder's snapshot is long, so a mismatch shows only the lines that differ
same() {
    if [ "$2" = "$3" ]; then ok "$1"; return; fi
    case "$2$3" in
        *$'\n'*) bad "$1:"; diff <(printf '%s\n' "$2") <(printf '%s\n' "$3") >&2 || true ;;
        *) bad "$1: got \"$2\", wanted \"$3\"" ;;
    esac
}
passes() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
fails() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then bad "$d (it succeeded)"; else ok "$d"; fi; }
# says DESC TEXT PATTERN
# shellcheck disable=SC2053  # the pattern is meant to match as one
says() { if [[ $2 == $3 ]]; then ok "$1"; else bad "$1: got \"$2\""; fi; }

# needs PART TOOL...
needs() {
    local part="$1" t; shift
    for t in "$@"; do
        command -v "$t" >/dev/null 2>&1 && continue
        if [ "${PK_REQUIRE:-0}" = 1 ]; then bad "$part needs $t"; else printf 'skip  %s: needs %s\n' "$part" "$t"; fi
        return 1
    done
}
# fresh NAME: an empty folder, and go there
fresh() { mkdir -- "$work/$1"; cd -- "$work/$1"; }
# names: what's in this folder, hidden files too
names() { find . -mindepth 1 -maxdepth 1 | sed 's|^\./||' | LC_ALL=C sort | tr '\n' ' '; }

# Answers typed ahead. term ANSWERS COMMAND
term() { printf '%b' "$1" | script -qec "$2" /dev/null 2>&1 | tr -d '\r' || true; }

# snap PATH: everything about a folder or file that has to survive
snap() {
    find "$1" -exec stat -c '%a %h %F %Y %n' -- {} + | LC_ALL=C sort
    find "$1" -type f -exec sha256sum {} + | LC_ALL=C sort
    find "$1" -type l -exec readlink {} \; | LC_ALL=C sort
}

# tree DIR: a folder with a bit of everything
tree() {
    mkdir -p -- "$1/sub/empty" "$1/shared" "$1/locked"
    cp -- "$repo"/*.sh "$1/"
    printf 'hi' >"$1/sub/a.txt"
    printf '' >"$1/sub/nothing"
    ln -s a.txt "$1/sub/link"
    ln -s nowhere "$1/sub/dangling"
    ln -- "$1/sub/a.txt" "$1/sub/hard"
    printf 'x' >"$1/sub/é \"quoted\" : 'name'.txt"
    chmod 600 "$1/decode.sh"; chmod 755 "$1/pack.sh"
    chmod 666 "$1/sub/nothing"; chmod 777 "$1/shared"
    printf 'y' >"$1/locked/f"
    touch -t 202001020304 "$1/sub/a.txt" "$1/sub/empty"
    chmod 555 "$1/locked"
}

if needs "fast mode" xz bzip3; then
    fresh fast
    tree docs
    before="$(snap docs)"
    out="$(bash "$pack" -f -i -a -k docs </dev/null 2>&1)" || bad "pack -f failed: $out"
    says "it says it checked the archive" "$out" '*checked*matches the original*'
    same "the original is kept" "$(snap docs)" "$before"
    a="$(find . -maxdepth 1 -name 'docs.tar.*' ! -name '*.sha256' | sed 's|^\./||')"
    passes "the archive's checksum is right" sha256sum -c "$a.sha256"
    same "no work folder is left" "$(find . -maxdepth 1 -name '.pack*')$(ls -A "$TMPDIR")" ""
    mv docs gone
    out="$(bash "$unpack" "$a" 2>&1)" || bad "unpack failed: $out"
    same "a folder comes back the same" "$(snap docs)" "$before"
    same "right where it was, with its checksums" "$(names)" "docs docs.sha256 gone "
    says "unpack checks the archive" "$out" "*checked '$a'*"
    says "and the files" "$out" "*checked 'docs': all * match*"
    passes "the checksums still work by hand" sha256sum -c docs.sha256

    # Some systems wrap tar so it won't make links that lead out of the
    # folder. Nothing pack does can change that, so look first.
    fresh links
    mkdir docs probe; ln -s /nowhere/at/all docs/out
    tar -cf - docs | tar -xf - -C probe 2>/dev/null || true
    if [ -L probe/docs/out ]; then
        bash "$pack" -f -I -A -D docs </dev/null >/dev/null 2>&1; bash "$unpack" docs.tar.* >/dev/null 2>&1
        same "a symlink to somewhere else comes back" "$(readlink docs/out)" /nowhere/at/all
    elif [ "${PK_REQUIRE:-0}" = 1 ]; then bad "this tar doesn't keep links that lead outside the folder"
    else printf "skip  links that lead outside: this tar doesn't keep them\n"; fi

    fresh fast_file
    printf 'some text\n' >file.txt; chmod 640 file.txt; touch -t 202001020304 file.txt
    before="$(snap file.txt)"
    passes "pack a single file and delete it" bash "$pack" -f -I -A -D file.txt </dev/null
    same "only the archive is left" "$(names)" "$(names | tr ' ' '\n' | sed -n 's/^file\.txt\.tar\..*/&/p') "
    passes "unpack it" bash "$unpack" file.txt.tar.*
    same "a file comes back the same" "$(snap file.txt)" "$before"
    same "without a folder around it" "$(names)" "file.txt "

    # What compresses to nothing much better one way or the other
    fresh pick
    head -c 300000 /dev/zero | tr '\000' 'a' >flat.txt
    passes "pack something flat" bash "$pack" -f -I -A -k flat.txt </dev/null
    same "one archive comes out" "$(find . -name 'flat.txt.tar.*' | wc -l | tr -d ' ')" 1

    i=0
    for n in 'with space' 'Live: 1999' 'say "hi" it'\''s' '-dash' 'é ñ 日本' 'star*[x]?' $'line\nbreak' 'back\slash' 'docs_2'; do
        i=$((i + 1))
        for m in -m -f; do
            [ "$m" = -f ] || command -v zpaq >/dev/null 2>&1 || continue
            fresh "name$i$m"
            mkdir -- "./$n"; printf 'x' >"./$n/f $n"
            before="$(snap "./$n")"
            if bash "$pack" "$m" -i -a -D -- "./$n" </dev/null >out 2>&1 && [ ! -e "./$n" ] \
                && bash "$unpack" ./*.tar.[xbz][zp][3a]* ./*.tar.xz >out2 2>&1 || [ -d "./$n" ]; then
                same "a folder called $(printf '%q' "$n") survives ($m)" "$(snap "./$n")" "$before"
            else
                bad "a folder called $(printf '%q' "$n") ($m): $(cat out out2)"
            fi
        done
    done

    fresh several
    mkdir one two; printf 1 >one/f; printf 2 >two/f
    passes "two targets" bash "$pack" -f -i -a -D one two </dev/null
    same "make an archive and a checksum each" "$(names | tr ' ' '\n' | sed 's/\.tar\.[a-z0-9]*/.T/' | tr '\n' ' ')" "one.T one.T.sha256 two.T two.T.sha256 "

    fresh clash
    mkdir docs out; printf new >docs/f; printf mine >out/docs.tar.xz; printf mine >out/docs.tar.bz3
    passes "pack next to archives of the same name" bash "$pack" -f -i -a -k -o out docs </dev/null
    same "leaves them alone" "$(cat out/docs.tar.xz out/docs.tar.bz3)" minemine
    a="$(find out -name 'docs_1.tar.*' ! -name '*.sha256')"
    mkdir back; mv "$a" back/
    passes "unpack docs_1" bash "$unpack" back/docs_1.tar.*
    same "it comes back as docs" "$(cat back/docs/f)" new

    fresh unpack_clash
    mkdir docs; printf new >docs/f
    bash "$pack" -f -i -A -k docs </dev/null >/dev/null 2>&1
    printf mine >docs/f
    passes "unpack next to a folder of the same name" bash "$unpack" docs.tar.*
    same "leaves it alone" "$(cat docs/f)" mine
    same "and comes out as docs_1" "$(cat docs_1/f)" new
    passes "with checksums that fit the new name" sha256sum -c docs_1.sha256

    fresh split
    mkdir docs; head -c 200000 /dev/urandom >docs/r
    before="$(snap docs)"
    passes "pack into parts" bash "$pack" -f -i -a -k -s 0.05MB docs </dev/null
    p="$(find . -name 'docs.tar.*.001' | sed 's|^\./||; s/\.001$//')"
    same "the parts are all there" "$(find . -name "$p.[0-9]*" | wc -l | tr -d ' ')" 4
    passes "the checksum covers every part" sha256sum -c "$p.sha256"
    mv docs gone
    cp "$p.002" keep
    printf 'X' | dd of="$p.002" bs=1 seek=100 conv=notrunc 2>/dev/null
    out="$(bash "$unpack" "$p.001" 2>&1)" && bad "a damaged part was accepted"
    says "a damaged part is named" "$out" "*'$p.002' is damaged*"
    rm "$p.002"
    out="$(bash "$unpack" "$p.001" 2>&1)" && bad "a missing part was accepted"
    says "a missing part is named" "$out" "*'$p.002' is missing*"
    mv "$p.sha256" aside
    out="$(bash "$unpack" "$p.001" 2>&1)" && bad "a missing part was accepted without a checksum"
    says "without the checksum file too" "$out" "*'$p.002' is missing*"
    same "nothing was deleted or left behind" "$(find . -name "$p.[0-9]*" | wc -l | tr -d ' ') $(find . -name '.unpack*')" "3 "
    mv keep "$p.002"; mv aside "$p.sha256"
    passes "with every part it unpacks" bash "$unpack" "$p.001"
    same "parts come back the same" "$(snap docs)" "$before"
    same "and the parts are gone" "$(names)" "docs docs.sha256 gone "

    # The check has to come before inner archives are opened and deleted
    fresh inside
    mkdir -p docs/deep; printf in >inner.txt; tar -czf docs/deep/inner.tgz inner.txt
    bash "$pack" -f -i -A -D docs </dev/null >/dev/null 2>&1
    cp docs.tar.* keep.bin; a="$(find . -name 'docs.tar.*' | sed 's|^\./||')"
    out="$(bash "$unpack" "$a" 2>&1)" || bad "unpack with an archive inside failed: $out"
    says "files are checked before inner archives are opened" "$out" "*checked 'docs': all 1 file(s) match*inner.tgz*"
    same "then the inner one is opened" "$(cat docs/deep/inner/inner.txt)" in
    rm -r docs docs.sha256; mv keep.bin "$a"
    bash "$unpack" -k "$a" >/dev/null 2>&1
    passes "-k keeps it, so the check still works later" sha256sum -c docs.sha256

    # A list that doesn't match what came out
    fresh wrong
    mkdir docs; printf right >docs/f; printf good >docs/g; sha256sum docs/f docs/g >docs.sha256
    printf wrong >docs/f; tar -czf docs/in.tgz docs.sha256
    tar -cJf docs.tar.xz docs docs.sha256; rm -r docs docs.sha256
    out="$(bash "$unpack" docs.tar.xz 2>&1)" && bad "a file that doesn't match was accepted"
    says "a file that doesn't match is named" "$out" '*docs/f*'
    passes "the archive is kept" test -f docs.tar.xz
    passes "and inner archives are left alone" test -f docs/docs/in.tgz

    # Someone else's .sha256 isn't for unpack to judge
    fresh foreign
    mkdir app; printf x >app/f; printf 'not a list\n' >app.sha256
    tar -cJf app.tar.xz app app.sha256; rm -r app app.sha256
    printf 'abc  other.iso\n' >app.tar.xz.sha256
    passes "another kind of .sha256 doesn't get in the way" bash "$unpack" app.tar.xz
    same "and one next to the archive stays" "$(names)" "app app.sha256 app.tar.xz.sha256 "

    # --- what has to keep the original ---
    fresh keep
    tree docs; before="$(snap docs)"
    mkdir bin
    cat >bin/xz <<'EOF'
#!/usr/bin/env bash
case "$*" in *--version*) printf 'xz (XZ Utils) 5\n' ;; *-dc*) printf 'junk' ;; *) printf 'x' ;; esac
EOF
    chmod 755 bin/xz
    out="$(PATH="$PWD/bin:$PATH" bash "$pack" -f -i -a -D docs </dev/null 2>&1)" && bad "an archive that doesn't match was accepted"
    says "an archive that doesn't match is thrown away" "$out" "*doesn't match the original*"
    same "the original is kept and nothing is left" "$(names) $(snap docs)" "bin docs  $before"
    printf '#!/usr/bin/env bash\ncase "$*" in *--version*) printf "xz (XZ Utils) 5\\n" ;; *) exit 1 ;; esac\n' >bin/xz
    fails "a compressor that fails" env PATH="$PWD/bin:$PATH" bash "$pack" -f -i -a -D docs </dev/null
    same "keeps the original and leaves nothing" "$(names) $(snap docs)" "bin docs  $before"
    rm bin/xz
    # A device with a space in its name, which pushes the columns over
    cat >bin/df <<'EOF'
#!/usr/bin/env bash
printf '%s\n' 'Filesystem 1024-blocks Used Available Capacity Mounted on' '/dev/x y 9 8 10 80% /'
EOF
    chmod 755 bin/df
    out="$(PATH="$PWD/bin:$PATH" bash "$pack" -f -i -a -D docs </dev/null 2>&1)" && bad "a full disk was accepted"
    says "a full disk is noticed before it starts" "$out" '*needs up to*'
    same "and nothing changes" "$(names) $(snap docs)" "bin docs  $before"

    # The second time it's hashed is right before deleting
    cat >bin/cmp <<'EOF'
#!/usr/bin/env bash
case "$*" in *check.hash*) printf late >>"$CHANGE" ;; esac
exec /usr/bin/env PATH="$REALPATH" cmp "$@"
EOF
    chmod 755 bin/cmp; rm bin/df
    for c in docs/vmv.sh docs/new; do
        out="$(env CHANGE="$PWD/$c" REALPATH="$PATH" PATH="$PWD/bin:$PATH" bash "$pack" -f -i -a -D docs </dev/null 2>&1)" && bad "a changed original was deleted"
        says "an original that changed meanwhile is kept ($c)" "$out" '*has changed since it was packed*'
        passes "it's still there" test -f docs/vmv.sh
    done

    fresh refuse
    mkdir real; printf x >real/f; ln -s real link; mkfifo pipe
    fails "a symlink is refused" bash "$pack" -f -y link </dev/null
    fails "with a slash after it too" bash "$pack" -f -y link/ </dev/null
    fails "a pipe is refused" bash "$pack" -f -y pipe </dev/null
    fails "/ is refused" bash "$pack" -f -y / </dev/null
    fails "the home folder is refused" bash "$pack" -f -y "$HOME" </dev/null
    fails "a folder around home is refused" bash "$pack" -f -y "$work" </dev/null
    fails "a mounted disk is refused" bash "$pack" -f -y /proc </dev/null
    fails "a missing file is refused" bash "$pack" -f -y nope </dev/null
    fails "one bad target stops all of them" bash "$pack" -f -y real nope </dev/null
    fails "the same target twice is refused" bash "$pack" -f -y real ./real </dev/null
    mkdir real/in
    fails "-o inside the target is refused" bash "$pack" -f -y -o real/in real </dev/null
    fails "a bad size is refused" bash "$pack" -f -y -s 5KB real </dev/null
    fails "-t 0 is refused" bash "$pack" -f -y -t 0 real </dev/null
    same "nothing was made" "$(names)" "link pipe real "
    if [ "$(id -u)" -ne 0 ]; then
        printf x >real/secret; chmod 000 real/secret
        fails "a file it can't read is refused" bash "$pack" -f -y real </dev/null
        same "before anything was made" "$(names)" "link pipe real "
        rm -f real/secret
    fi
    rc=0; out="$(bash "$pack" -f real </dev/null 2>&1)" || rc=$?
    same "no terminal and no answers exits 2" "$rc" 2
    says "and names the flags" "$out" '*-i or -I, -a or -A, -D or -k*'
    fails "sourcing it is refused" bash -c ". '$pack'"

    fresh dot
    mkdir here; printf x >here/f
    passes "pack . works" bash -c "cd here && bash '$pack' -f -I -A -k . </dev/null"
    passes "and goes next to the folder" bash -c 'ls here.tar.*'

    fresh empty
    mkdir nothing; : >zero
    passes "an empty folder and an empty file" bash "$pack" -f -i -A -D nothing zero </dev/null
    passes "unpack again" bash "$unpack" nothing.tar.* zero.tar.*
    same "and come back" "$([ -d nothing ] && printf d)$([ -f zero ] && printf f)" df
fi

# --- unpack on archives from elsewhere ---
if needs "folder layers" tar gzip xz; then
    fresh layers
    mkdir docs firefox loose; printf x >docs/f; printf x >firefox/f; printf x >loose/a; printf x >loose/b
    tar -czf docs.tar.gz docs; tar -czf firefox-150.tar.gz firefox; tar -czf photos.tgz -C loose a b
    tar -czf two.tgz docs firefox
    mkdir t; mv ./*.gz ./*.tgz t/; cd t
    passes "unpack four kinds" bash "$unpack" docs.tar.gz firefox-150.tar.gz photos.tgz two.tgz
    same "a folder with the archive's name loses the extra layer" "$(find docs | LC_ALL=C sort | tr '\n' ' ')" "docs docs/f "
    same "one with another name keeps it" "$(find firefox-150 -type f)" firefox-150/firefox/f
    same "loose files get a folder" "$(find photos -type f | LC_ALL=C sort | tr '\n' ' ')" "photos/a photos/b "
    same "and so do two folders" "$(find two -type f | LC_ALL=C sort | tr '\n' ' ')" "two/docs/f two/firefox/f "
    same "no temp folders are left" "$(find . -name '.unpack*')" ""
fi

if needs "smallest mode" zpaq xz bzip3; then
    fresh max
    tree docs; before="$(snap docs)"
    passes "pack -m" bash "$pack" -m -i -a -D docs </dev/null
    same "makes a zpaq and deletes the original" "$(names)" "docs.tar.zpaq docs.tar.zpaq.sha256 "
    passes "unpack opens it" bash "$unpack" docs.tar.zpaq
    same "a folder comes back the same from zpaq" "$(snap docs)" "$before"
    printf 'hello\n' >tiny.txt
    passes "pack -m on a tiny file" bash "$pack" -m -I -A -k tiny.txt </dev/null
    fails "picks something smaller than zpaq" test -e tiny.txt.tar.zpaq

    fresh damaged
    mkdir docs; head -c 100000 /dev/urandom >docs/r
    # By hand, since pack picks something else for a file this small
    tar -cf docs.tar docs; zpaq a docs.tar.zpaq docs.tar -m1 >/dev/null 2>&1; rm -r docs docs.tar
    printf 'XXXX' | dd of=docs.tar.zpaq bs=1 seek=50000 conv=notrunc 2>/dev/null
    fails "a damaged zpaq is refused" bash "$unpack" docs.tar.zpaq
    same "and kept, with nothing left behind" "$(names)" "docs.tar.zpaq "

    fresh escape
    mkdir a b; printf evil >b/x.tar
    (cd a && zpaq a ../bad.tar.zpaq ../b/x.tar -m1 >/dev/null 2>&1)
    mkdir -p deep/er; mv bad.tar.zpaq deep/er/; rm -r b
    out="$(bash "$unpack" deep/er/bad.tar.zpaq 2>&1)" && bad "a zpaq with ../ in it was opened"
    says "a zpaq with ../ in it is refused" "$out" '*outside its folder*'
    same "and wrote nothing" "$(find . -name 'x.tar')" ""
    mkdir m; printf 1 >m/a; printf 2 >m/b
    zpaq a many.tar.zpaq m -m1 >/dev/null 2>&1
    fails "a zpaq that isn't from pack is refused" bash "$unpack" many.tar.zpaq
    passes "and kept" test -f many.tar.zpaq

    # Stopping it while zpaq is busy. zpaq is a stand-in that takes a minute.
    fresh stop
    tree docs; before="$(snap docs)"
    mkdir bin
    cat >bin/zpaq <<'EOF'
#!/usr/bin/env bash
printf '%s' "$$" >"$ZPID"
sleep 60
EOF
    chmod 755 bin/zpaq
    for sig in TERM INT HUP; do
        rm -f zpid
        # A background job ignores Ctrl+C unless it's in a group of its own
        set -m
        ZPID="$PWD/zpid" PATH="$PWD/bin:$PATH" bash "$pack" -m -i -a -D docs </dev/null >/dev/null 2>&1 &
        pid=$!
        set +m
        for _ in $(seq 1 100); do [ ! -s zpid ] || break; sleep 0.1; done
        t0=$SECONDS
        kill -"$sig" "$pid"; rc=0; wait "$pid" || rc=$?
        if [ "$rc" -gt 128 ] && [ "$((SECONDS - t0))" -lt 10 ]; then ok "SIG$sig stops it right away"; else bad "SIG$sig: rc $rc after $((SECONDS - t0)) s"; fi
        for _ in $(seq 1 30); do kill -0 "$(cat zpid)" 2>/dev/null || break; sleep 0.1; done
        fails "zpaq is stopped as well (SIG$sig)" kill -0 "$(cat zpid)"
        rm -f zpid
        same "the original is kept and nothing is left (SIG$sig)" "$(names)$(ls -A "$TMPDIR") $(snap docs)" "bin docs  $before"
    done
fi

if needs "questions" script xz bzip3 zpaq gpg; then
    fresh ask
    mkdir docs; printf x >docs/f
    out="$(term '2\ny\nn\nn\n' "bash '$pack' docs")"
    says "it shows both choices" "$out" '*1  smallest*2  fast*'
    passes "no keeps the original" test -d docs
    passes "a no on the archive's checksum means none" test ! -e docs.tar.xz.sha256 -a ! -e docs.tar.bz3.sha256
    rm docs.tar.*
    term '2\n\n\n\n' "bash '$pack' docs" >/dev/null
    passes "Enter keeps the original too" test -d docs
    passes "and writes the checksum" bash -c 'ls docs.tar.*.sha256'
    rm docs.tar.*
    term '2\n\n\nsure\n' "bash '$pack' docs" >/dev/null
    passes "so does anything that isn't yes" test -d docs
    rm docs.tar.*
    term '1\n\n\ny\n' "bash '$pack' docs" >/dev/null
    passes "yes deletes it" test ! -e docs

    fresh crypt
    tree docs; before="$(snap docs)"
    fails "-e without a terminal is refused" bash "$pack" -f -y -e docs </dev/null
    out="$(term 'one\ntwo\nsecret\nsecret\n' "bash '$pack' -f -i -a -D -e -s 0.02MB docs")"
    says "two different passwords are asked again" "$out" "*don't match*"
    passes "the original is deleted" test ! -e docs
    p="$(find . -name 'docs.tar.*.gpg.001' | sed 's|^\./||')"
    passes "encrypted parts come out" test -n "$p"
    fails "what's inside can't be read" grep -rqF pw_manager .
    out="$(term 'wrong\n' "bash '$unpack' '$p'")"
    says "a wrong password is refused" "$out" '*wrong password*'
    passes "and the parts are kept" test -f "$p"
    fails "without a terminal it's left alone" bash "$unpack" "$p" </dev/null
    term 'secret\n' "bash '$unpack' '$p'" >/dev/null
    same "the right one gives the same folder back" "$(snap docs)" "$before"

    # Files of pw_manager and folder_encrypt, and pack's own inside others
    fresh vaults
    mkdir box; printf v >box/vault.gpg; printf v >box/old.tar.gz.gpg; printf v >box/docs.tar.xz.gpg
    tar -czf outer.tgz box
    passes "an archive with .gpg files in it unpacks" bash "$unpack" outer.tgz
    same "and they're left alone" "$(find outer -type f | LC_ALL=C sort | tr '\n' ' ')" "outer/box/docs.tar.xz.gpg outer/box/old.tar.gz.gpg outer/box/vault.gpg "
    fails "a vault on its own is refused" bash "$unpack" box/vault.gpg
fi

# The screen that comes up with nothing to pack given
if needs "settings screen" script xz bzip3 zpaq gpg; then
    # Runs COMMAND in a terminal and gives each answer once it's asked for
    # one: after the last answer there's new output, it has stopped coming,
    # and it doesn't end in a line break. An answer that starts with ! is a
    # command to run in between. Typing ahead, like term does, goes wrong
    # here, since half the questions change the terminal's mode.
    # answers COMMAND ANSWER...
    answers() {
        local cmd="$1" log="$work/screen.log" a seen=0 now last calm
        shift
        : >"$log"
        for a in "$@"; do
            last=-1; calm=0
            for _ in $(seq 1 600); do
                now="$(wc -c <"$log")"
                if [ "$now" -gt "$seen" ] && [ "$now" -eq "$last" ] && [ -n "$(tail -c 1 "$log")" ]; then
                    calm=$((calm + 1)); [ "$calm" -lt 3 ] || break
                else calm=0; fi
                last=$now
                sleep 0.1
            done
            case $a in
                "!"*) bash -c "${a#!}" ;;
                "^D") seen=$now; printf '\004' ;;
                *) seen=$now; printf '%b\n' "$a" ;;
            esac
        done | timeout 120 script -qefc "$cmd; printf 'rc=%d' \$?" "$log" >/dev/null 2>&1 || true
        out="$(tr -d '\r' <"$log")"
    }
    # screen N: the Nth time it was drawn
    screen() { awk -v n="$1" -v RS='\033\\[H\033\\[2J' 'NR == n + 1' <<<"$out"; }
    # Ctrl+A and Ctrl+K, to clear what a question already has filled in
    clear='\x01\x0b'
    export TERM=xterm NO_COLOR=1
    fresh screen
    mkdir docs 'my notes'; printf x >docs/f; printf y >'my notes/g'; printf z >docs/h
    everything="$(snap docs)$(snap 'my notes')"

    rc=0; out="$(bash "$pack" </dev/null 2>&1)" || rc=$?
    same "without a terminal it exits 2" "$rc" 2
    says "and shows the help" "$out" 'Usage: pack*'
    answers "bash '$pack'" q
    says "pack alone opens the screen" "$(screen 1)" '* 1  Files, folders*(not set)*10  Tool output*Enter start*'
    says "smallest is filled in, and asking about the original" "$(screen 1)" '*smallest (zpaq)*ask once*'
    says "q leaves it with 0" "$out" '*rc=0*'
    answers "bash '$pack'" ^D
    says "so does Ctrl+D" "$out" '*rc=0*'
    answers "bash '$pack'" '' 11 abc 99999999999999999999 q
    says "Enter with nothing to pack doesn't start" "$(screen 2)" "*Can't start yet:*nothing to pack*"
    says "a number that isn't there is refused" "$(screen 3)" "*Unknown choice '11'*"
    says "and so is a word" "$(screen 4)" "*Unknown choice 'abc'*"
    says "and a number that's far too long" "$(screen 5)" "*Unknown choice '9999*"

    answers "bash '$pack'" 1 nope docs ./docs/ '"my notes"' '' q
    says "a path that isn't there is refused" "$out" "*'nope' doesn't exist*"
    says "the same one twice too" "$out" '*is given twice*'
    says "both are listed, with their sizes" "$(screen 2)" '*2 of them, 3 B*/docs (2 files, 2 B)*/my notes (1 file, 1 B)*'
    says "with an estimate" "$(screen 2)" '*smallest (zpaq), about *'
    printf x >"$HOME/it's home.txt"
    # shellcheck disable=SC2088  # pack is the one to expand the tilde
    answers "bash '$pack'" 1 'my\\ notes/' "'$work/screen/docs'" 1 "~/it's home.txt" '' \
        1 2 "'$HOME/it'\\\\''s home.txt'" '' q
    says "backslashes, quotes and ~ work, and a number takes one off" \
        "$(screen 2)" "*$work/screen/docs (2 files, 2 B)*$HOME/it's home.txt (1 B)*"
    says "the quotes around an apostrophe too" "$(screen 3)" "*2 of them*$HOME/it's home.txt (1 B)*"

    answers "bash '$pack'" 2 2 3 0 "${clear}007" 4 5 '12 parsecs' "${clear}700MB" 6 7 8 out y 9 2 10 n q
    says "2 sets the compression" "$(screen 2)" '*fast (xz or bzip3)*'
    says "3 refuses 0 threads and takes 7" "$(screen 3)" '*Threads * 7*'
    says "4 turns encryption on, with a warning" "$(screen 4)" '*Encrypt *yes, asks for a password*lost password*'
    says "5 refuses a size it can't read and takes 700MB" "$(screen 5)" '*into parts of 700.0 MiB*'
    says "6 turns the checksums of the files off" "$(screen 6)" '*Of the files      no*'
    says "7 turns the archive's off" "$(screen 7)" '*Of the archive    no*'
    says "8 creates the folder" "$(screen 8)" "*Archive           $work/screen/out*"
    says "9 sets what happens to the original" "$(screen 9)" '*Original          delete it once*'
    says "10 shows the tools' output" "$(screen 10)" '*Tool output       shown*'
    says "n turns the dry run on" "$(screen 11)" '*dry run: ON*'
    says "and the rest is still set" "$(screen 11)" '*fast*Threads * 7*yes, asks*700.0 MiB*files      no*archive    no*/out*delete it once*shown*'
    passes "the folder is there" rmdir out
    answers "bash '$pack' -f -t 3 -e -s 1G -o '$HOME' -I -A -D -n" 2 q 3 "$clear" 4 5 "$clear" 8 "$clear" 9 1 q
    says "options fill the screen in" "$(screen 1)" "*fast*Threads * 3*yes, asks*1.0 GiB*files      no*archive    no*$HOME*delete it once*ON*"
    says "q leaves the compression as it was" "$(screen 2)" '*fast*'
    says "and the rest goes back with an empty answer" "$(screen 7)" "*every core*Encrypt           no*Split             no*next to the original*ask once*"
    answers "bash '$pack'" 1 docs '' 8 docs/new q
    says "the archive can't go inside what's packed" "$(screen 3)" "*next to the original*can't go inside it*"
    same "none of that changed anything" "$(snap docs)$(snap 'my notes')" "$everything"

    answers "bash '$pack'" 1 docs '' n ''
    says "a dry run shows the estimates and stops" "$out" '*Dry run, nothing was packed.*rc=0*'
    same "and packs nothing" "$(names)" "docs my notes "
    answers "bash '$pack'" 1 docs 'my notes' '' 2 2 '' ''
    says "Enter packs them all and asks about the originals" "$out" '*Delete all 2 originals*rc=0*'
    passes "Enter there keeps them" test -d docs -a -d 'my notes'
    passes "with the checksum that's on by default" bash -c 'sha256sum -c docs.tar.*.sha256 && sha256sum -c "my notes".tar.*.sha256'
    rm -- *.tar.*
    answers "bash '$pack' -f -D" 1 docs '' '' '' q
    says "deleting without asking has to be confirmed first" "$out" "*can't be undone*"
    same "and Enter there goes back" "$(names)" "docs my notes "
    answers "bash '$pack' -f -D" 1 docs '' 4 '' y secret secret
    passes "yes packs it, encrypted, and deletes it" bash -c 'test ! -e docs && ls docs.tar.*.gpg'

    # Things that change while the screen is open
    fresh later
    mkdir docs; printf x >docs/f
    answers "bash '$pack' -f" 1 docs '' '!printf more >docs/late' '' n
    # shellcheck disable=SC2016  # expands in the bash it starts
    passes "a file added while the screen was open is packed too" bash -c 'for f in docs.tar.*3 docs.tar.xz; do case $f in *.xz) xz -dc "$f" ;; *) bzip3 -d -c "$f" ;; esac; done 2>/dev/null | tar -t | grep docs/late'
    rm -- docs.tar.*
    answers "bash '$pack' -f" 1 docs '' '!mv docs gone' '' q
    says "one that's gone by then is taken off, and nothing starts" "$(screen 3)" \
        "*(not set)*Can't start yet:*'$work/later/docs' doesn't exist, so it's off the list*"
    same "no temp files are left" "$(names)$(ls -A "$TMPDIR")" "gone "
    unset NO_COLOR
fi

printf '\n%d passed, %d failed\n' "$pass" "$failed"
[ "$failed" -eq 0 ]
