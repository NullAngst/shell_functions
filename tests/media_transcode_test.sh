#!/usr/bin/env bash
#
# Tests for media_transcode.sh and media_transcode_podman.sh.
#
# Makes small test clips with ffmpeg and runs real encodes on them (libx265,
# ultrafast), so it needs ffmpeg and ffprobe with libx265. Without them it's
# skipped, unless MT_REQUIRE=1 (CI sets that).
#
# The podman variant runs through a stand-in "podman" that runs the local
# ffmpeg instead of a container, and refuses any path that wasn't mounted,
# the way a real container couldn't see it. So this checks the variant's
# plumbing, not the image or a GPU.
#
# Nothing here touches your real home folder: HOME points into a temp folder.
# Takes a minute or two.
#
# Run it from anywhere: bash tests/media_transcode_test.sh

set -euo pipefail

here="$(cd -- "$(dirname -- "$0")" && pwd -P)"
base="$here/../media_transcode.sh"
podv="$here/../media_transcode_podman.sh"
if [ ! -f "$base" ] || [ ! -f "$podv" ]; then
    printf 'media_transcode scripts not found next to tests/\n' >&2
    exit 1
fi

# The list goes into a variable first: grep -q would stop reading early, and
# with pipefail ffmpeg's SIGPIPE would count as a failure
encoders=""
if command -v ffmpeg >/dev/null 2>&1; then encoders=$(ffmpeg -hide_banner -encoders 2>/dev/null || true); fi
if ! command -v ffprobe >/dev/null 2>&1 || [[ $encoders != *libx265* ]]; then
    if [ "${MT_REQUIRE:-0}" = 1 ]; then
        printf 'ffmpeg with libx265 is required (MT_REQUIRE=1)\n' >&2
        exit 1
    fi
    printf 'skipped: needs ffmpeg and ffprobe with libx265\n'
    exit 0
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/mt_test.XXXXXX")"
work="$(cd -- "$work" && pwd -P)"
finish() { rm -rf -- "$work"; }
trap finish EXIT

export HOME="$work/home"
unset XDG_CONFIG_HOME XDG_STATE_HOME
mkdir -p -- "$HOME"

pass=0
failed=0
ok()  { pass=$((pass + 1)); printf 'ok    %s\n' "$1"; }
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
# streams FILE TYPE: how many streams of that type (a, s, v)
streams() {
    ffprobe -v error -select_streams "$2" -show_entries stream=index -of csv=p=0 "$1" | wc -l | tr -d ' '
}
# langs FILE TYPE: their language tags, comma separated, "-" for none
langs() {
    ffprobe -v error -select_streams "$2" -show_entries stream_tags=language -of csv=p=0 "$1" \
        | awk '{ printf "%s%s", (NR > 1 ? "," : ""), ($0 == "" ? "-" : $0) }'
}
# flags FILE TYPE: language:default for each track, like "jpn:1,eng:0"
flags() {
    ffprobe -v error -select_streams "$2" -show_entries stream_disposition=default:stream_tags=language \
        -of csv=p=0 "$1" | awk -F, '{ printf "%s%s:%s", (NR > 1 ? "," : ""), $2, $1 }'
}

# --- Test clips ---------------------------------------------------------------
media="$work/media"
mkdir -p -- "$media"
printf '1\n00:00:00,000 --> 00:00:02,000\nhello\n' > "$media/s.srt"
# Four audio tracks (eng, fre, untagged, jpn), three subtitles (eng, spa, untagged)
ffmpeg -v error -f lavfi -i testsrc=s=320x240:d=3 \
    -f lavfi -i sine=d=3 -f lavfi -i sine=f=500:d=3 -f lavfi -i sine=f=700:d=3 -f lavfi -i sine=f=900:d=3 \
    -i "$media/s.srt" -i "$media/s.srt" -i "$media/s.srt" \
    -map 0 -map 1 -map 2 -map 3 -map 4 -map 5 -map 6 -map 7 -c:v libx264 -c:a flac -c:s srt \
    -metadata:s:a:0 language=eng -metadata:s:a:1 language=fre -metadata:s:a:3 language=jpn \
    -metadata:s:s:0 language=eng -metadata:s:s:1 language=spa \
    -y "$media/langs.mkv"
# Three audio tracks and two English subtitles, none of the subtitles marked
# default. What differs is the order, and which audio is marked default.
# main_clip NAME LANG LANG LANG FLAG FLAG FLAG
main_clip() {
    ffmpeg -v error -f lavfi -i testsrc=s=320x240:d=1 \
        -f lavfi -i sine=d=1 -f lavfi -i sine=f=500:d=1 -f lavfi -i sine=f=700:d=1 -i "$media/s.srt" -i "$media/s.srt" \
        -map 0 -map 1 -map 2 -map 3 -map 4 -map 5 -c:v libx264 -c:a flac -c:s srt \
        -metadata:s:a:0 "language=$2" -metadata:s:a:1 "language=$3" -metadata:s:a:2 "language=$4" \
        -metadata:s:s:0 language=eng -metadata:s:s:1 language=eng \
        -disposition:v default -disposition:a:0 "$5" -disposition:a:1 "$6" -disposition:a:2 "$7" -disposition:s 0 \
        -y "$media/$1.mkv"
}
main_clip jfirst  jpn eng fre default+original 0 0
main_clip jsecond eng jpn fre 0 default 0
main_clip jnoflag jpn eng fre 0 0 0
main_clip jall    jpn eng fre default default default
main_clip efirst  eng jpn fre default 0 0
main_clip juntag  jpn und fre default 0 0
main_clip jmixed  jpn und eng default 0 0
main_clip jnone   jpn fre spa default 0 0
# Eleven minutes at a tiny bitrate: re-encoded at quality 0 it can only grow
ffmpeg -v error -f lavfi -i "testsrc=s=160x90:d=660:r=10" -c:v libx264 -crf 51 -preset veryfast -y "$media/grow.mkv"
# The same with a French track to leave out, which is too small to make up for
# it. Both tracks run the full length, like a real file's: ffmpeg 7 and 8
# report the time of the track that's furthest behind, so one that ended after
# a second would hold the progress there.
ffmpeg -v error -i "$media/grow.mkv" -f lavfi -i sine=d=660:r=8000 -f lavfi -i sine=d=660:r=8000 \
    -map 0 -map 1 -map 2 -c:v copy -c:a aac -b:a 8k \
    -metadata:s:a:0 language=eng -metadata:s:a:1 language=fre -y "$media/growfre.mkv"
# Shrinks to about half. Its two subtitle tracks have a line each near the
# start and one later on, which is what threw the 10% check off in ffmpeg 7
# and 8 (see progress_meter).
printf '1\n00:01:00,000 --> 00:01:02,000\nhi\n\n2\n00:01:20,000 --> 00:01:22,000\nhi\n' > "$media/a.srt"
printf '1\n00:00:05,000 --> 00:00:07,000\nhi\n\n2\n00:07:00,000 --> 00:07:02,000\nhi\n' > "$media/b.srt"
ffmpeg -v error -f lavfi -i "testsrc2=s=160x90:d=660:r=10" -i "$media/a.srt" -i "$media/b.srt" -map 0 -map 1 -map 2 \
    -c:v libx264 -crf 12 -preset ultrafast -c:s copy -metadata:s:s:0 language=eng -metadata:s:s:1 language=eng \
    -y "$media/sparse.mkv"
# Long enough at 1080p that a slow encode is still running when it's killed
ffmpeg -v error -f lavfi -i testsrc2=s=1920x1080:d=30 -c:v libx264 -preset ultrafast -y "$media/long.mkv"
# HDR10 (PQ, BT.2020)
ffmpeg -v error -f lavfi -i testsrc2=s=640x360:d=1 -vf format=yuv420p10le -c:v libx265 \
    -x265-params colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:log-level=error \
    -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc -y "$media/hdr.mkv"

# A second of 1080p, for the 480p check
ffmpeg -v error -f lavfi -i testsrc2=s=1920x1080:d=1 -c:v libx264 -preset ultrafast -y "$media/hd.mkv"
# Exactly 500 MiB, and one byte more. Sparse, so they take no room, and not
# video, which is fine: these only check which files get picked.
mkdir -p -- "$work/sizes"
dd if=/dev/null of="$work/sizes/at.mkv" bs=1 seek=524288000 2>/dev/null
dd if=/dev/null of="$work/sizes/over.mkv" bs=1 seek=524288001 2>/dev/null

# fresh NAME FILE...: an empty folder with copies of the clips
fresh() {
    local d="$work/$1"; shift
    rm -rf -- "$d"; mkdir -p -- "$d"
    local f
    for f in "$@"; do cp -- "$media/$f" "$d/"; done
    printf '%s' "$d"
}

common=(--larger-than 0 --max-height 0 --x265-preset ultrafast --encoder cpu)

# --- Stand-in podman ----------------------------------------------------------------
mkdir -p -- "$work/bin"
cat > "$work/bin/podman" <<'SHIM'
#!/usr/bin/env bash
# Runs the local ffmpeg in place of the container. Refuses absolute paths
# that weren't mounted with -v, like a real container would.
case $1 in
    pull|image) exit 0 ;;
    run) shift ;;
    *) exit 125 ;;
esac
mounts=(); ep=""
while [ $# -gt 0 ]; do
    case $1 in
        -v) mounts+=("${2%%:*}"); shift 2 ;;
        --entrypoint) ep=$2; shift 2; shift; break ;;
        --device|--group-add) shift 2 ;;
        *) shift ;;
    esac
done
[ -n "$ep" ] || exit 125
args=()
for a in "$@"; do
    case $a in /usr/local/bin/*) a=${a##*/} ;; esac
    if [[ $a == /* && $a != /dev/* ]]; then
        seen=0
        for m in "${mounts[@]}"; do case $a in "$m"|"$m"/*) seen=1 ;; esac; done
        [ "$seen" -eq 1 ] || { printf 'stand-in podman: %s is not mounted\n' "$a" >&2; exit 125; }
    fi
    args+=("$a")
done
exec "${ep##*/}" "${args[@]}"
SHIM
chmod +x "$work/bin/podman"

# --- The progress meter on its own ---------------------------------------------------
# meter SCRIPT LIMIT RATE KB_PER_FRAME TIMES: run progress_meter on made-up
# ffmpeg progress for a 600 second file at 10 fps, one update every 300
# frames. TIMES is what it says for out_time_us: "right", or how ffmpeg 7 and 8
# get it wrong: "old" sits at 5 seconds, then jumps to 80 at 420, and "none"
# is N/A all the way. Prints STOPPED if it would have stopped the encode.
meter() {
    {
        printf 'set -euo pipefail\n'
        for f in fmt_hms fmt_size progress_meter; do sed -n -e "/^$f() {.*}\$/p" -e "/^$f() {\$/,/^}/p" "$1"; done
        printf 'trap "printf STOPPED" USR2\n'
        printf 'progress_meter 600000000 "%s" "%s"\n' "$2" "$3"
    } > "$work/meter.sh"
    awk -v kb="$4" -v times="$5" 'BEGIN {
        for (f = 300; f <= 6000; f += 300) {
            s = f / 10; t = s * 1000000
            if (times == "old") t = (s < 420) ? 5000000 : 80000000
            if (times == "none") t = "N/A"
            printf "frame=%d\ntotal_size=%d\nout_time_us=%s\nspeed=N/A\nprogress=%s\n", f, f * kb * 1024, t, (f == 6000 ? "end" : "continue")
        }
    }' | bash "$work/meter.sh" 2>&1
}

# --- Both scripts ----------------------------------------------------------------
for script in "$base" "$podv"; do
    name=${script##*/}
    run=(bash "$script")
    if [ "$script" = "$podv" ]; then run=(env "PATH=$work/bin:$PATH" bash "$script"); fi
    printf '\n## %s\n' "$name"

    passes "$name: --help works" "${run[@]}" --help
    fails "$name: an unknown option fails" "${run[@]}" --bogus

    d=$(fresh "$name.lang" langs.mkv)
    passes "$name: encodes with the defaults" "${run[@]}" -i "$d" "${common[@]}" --give-up-at 0 -y
    out="$d/langs_shrunk.mkv"
    if [ -f "$out" ]; then
        same "$name: default keeps English and untagged audio" "$(langs "$out" a)" "eng,-"
        same "$name: default keeps English and untagged subtitles" "$(langs "$out" s)" "eng,-"
        passes "$name: the original is kept by default" test -f "$d/langs.mkv"
    else
        bad "$name: no output file"
    fi

    d=$(fresh "$name.nomatch" langs.mkv)
    "${run[@]}" -i "$d" "${common[@]}" --give-up-at 0 --audio-languages kor --subtitle-languages kor -y >/dev/null 2>&1 || true
    same "$name: no audio in a listed language keeps all audio" "$(streams "$d/langs_shrunk.mkv" a)" "4"
    same "$name: no matching subtitles keeps only untagged ones" "$(langs "$d/langs_shrunk.mkv" s)" "-"

    d=$(fresh "$name.all" langs.mkv)
    "${run[@]}" -i "$d" "${common[@]}" --give-up-at 0 --audio-languages "" --subtitle-languages "" -y >/dev/null 2>&1 || true
    same "$name: empty lists keep every audio track" "$(streams "$d/langs_shrunk.mkv" a)" "4"
    same "$name: empty lists keep every subtitle" "$(streams "$d/langs_shrunk.mkv" s)" "3"

    d=$(fresh "$name.twocodes" langs.mkv)
    "${run[@]}" -i "$d" "${common[@]}" --give-up-at 0 --audio-languages en,ja -y >/dev/null 2>&1 || true
    same "$name: two-letter codes match three-letter tags" "$(langs "$d/langs_shrunk.mkv" a)" "eng,-,jpn"

    # The default audio track stays, and stays the default
    d=$(fresh "$name.main" jfirst.mkv jsecond.mkv jnoflag.mkv jall.mkv efirst.mkv)
    "${run[@]}" -i "$d" "${common[@]}" --give-up-at 0 -y > "$work/main.log" 2>&1 || true
    same "$name: a Japanese default is kept next to English" "$(flags "$d/jfirst_shrunk.mkv" a)" "jpn:1,eng:0"
    same "$name: also when it isn't the first track" "$(flags "$d/jsecond_shrunk.mkv" a)" "eng:0,jpn:1"
    same "$name: with no default marked, the first track is it" "$(flags "$d/jnoflag_shrunk.mkv" a)" "jpn:1,eng:0"
    same "$name: with all marked, the first track is it" "$(flags "$d/jall_shrunk.mkv" a)" "jpn:1,eng:1"
    same "$name: an English default keeps English only" "$(flags "$d/efirst_shrunk.mkv" a)" "eng:1"
    same "$name: its other flags stay too" \
        "$(ffprobe -v error -select_streams a:0 -show_entries stream_disposition=original -of csv=p=0 "$d/jfirst_shrunk.mkv")" "1"
    passes "$name: the plan line says so" grep -q 'Audio : 2 copied, 1 left out (fre), default track kept (jpn)' "$work/main.log"
    same "$name: subtitles that were off stay off" "$(flags "$d/jfirst_shrunk.mkv" s)" "eng:0,eng:0"
    same "$name: a subtitle marked default stays marked" "$(flags "$work/$name.lang/langs_shrunk.mkv" s | cut -d, -f1)" "eng:1"
    # --keep-default-audio no: listed languages and untagged tracks, nothing else
    d=$(fresh "$name.nomain" jfirst.mkv jnoflag.mkv jall.mkv efirst.mkv juntag.mkv jmixed.mkv jnone.mkv)
    "${run[@]}" -i "$d" "${common[@]}" --give-up-at 0 --keep-default-audio no -y > "$work/nomain.log" 2>&1 || true
    same "$name: no leaves out a Japanese default, English takes over" "$(flags "$d/jfirst_shrunk.mkv" a)" "eng:1"
    same "$name: no does the same with no default marked" "$(flags "$d/jnoflag_shrunk.mkv" a)" "eng:1"
    same "$name: no does the same with all marked" "$(flags "$d/jall_shrunk.mkv" a)" "eng:1"
    same "$name: no keeps an English default" "$(flags "$d/efirst_shrunk.mkv" a)" "eng:1"
    same "$name: no keeps just the untagged track when none is listed" \
        "$(ffprobe -v error -select_streams a -show_entries stream_disposition=default -of csv=p=0 "$d/juntag_shrunk.mkv")" "1"
    same "$name: no gives the default to a listed language before an untagged track" \
        "$(ffprobe -v error -select_streams a -show_entries stream_disposition=default -of csv=p=0 "$d/jmixed_shrunk.mkv" | tr '\n' ' ')" "0 1 "
    same "$name: no keeps all audio rather than none" "$(flags "$d/jnone_shrunk.mkv" a)" "jpn:1,fre:0,spa:0"
    passes "$name: the plan line says which track took over" \
        grep -q 'Audio : 1 copied, 2 left out (jpn,fre), default is now eng (was jpn)' "$work/nomain.log"
    fails "$name: --keep-default-audio takes only yes or no" "${run[@]}" -i "$d" --encoder cpu --keep-default-audio maybe -n -y

    d=$(fresh "$name.mainenc" jsecond.mkv)
    "${run[@]}" -i "$d" "${common[@]}" --give-up-at 0 --lossless-audio aac -y >/dev/null 2>&1 || true
    same "$name: the default survives an audio re-encode" "$(flags "$d/jsecond_shrunk.mkv" a)" "eng:0,jpn:1"

    d=$(fresh "$name.grow" grow.mkv)
    "${run[@]}" -i "$d" "${common[@]}" --quality 0 -y > "$work/grow.log" 2>&1 || true
    passes "$name: a file on track to grow is stopped early" grep -q 'At 10% it is on track' "$work/grow.log"
    passes "$name: nothing is left behind" test ! -e "$d/grow_shrunk.mkv"
    passes "$name: it goes on the no-gain list" grep -q 'grow.mkv' "$d/.media_transcode/no-gain.list"

    d=$(fresh "$name.sparse" sparse.mkv)
    "${run[@]}" -i "$d" "${common[@]}" --quality 28 -y > "$work/sparse.log" 2>&1 || true
    passes "$name: sparse subtitles don't get a shrinking file rejected" test -f "$d/sparse_shrunk.mkv"
    passes "$name: and its progress reaches the end" grep -qE '^ *(9[0-9]|100)\.[0-9]%' "$work/sparse.log"
    # 6000 KB when it's done
    for t in right old none; do
        fails "$name: progress time $t: on track for 86% carries on" grep -q STOPPED <<< "$(meter "$script" 7168000 10/1 1 "$t")"
        passes "$name: progress time $t: on track for twice the size stops" \
            grep -qE 'At 10%.*STOPPED|STOPPED.*At 10%' <<< "$(meter "$script" 7168000 10/1 2.4 "$t" | tr '\n' ' ')"
    done
    fails "$name: a wrong time leaves room for a wrong frame rate" \
        grep -q STOPPED <<< "$(meter "$script" 7168000 10/1 1.3 old)"
    passes "$name: a right one doesn't need to" grep -q STOPPED <<< "$(meter "$script" 7168000 10/1 1.3 right)"
    fails "$name: a wrong time and no frame rate leaves it to the size cap" \
        grep -q STOPPED <<< "$(meter "$script" 7168000 0/0 2.4 old)"

    # --use-if-cleaned. At --give-up-at 1 every new file is too big, so what
    # gets through does so because of the flag. langs.mkv loses fre and jpn
    # audio and spa subtitles, hd.mkv has nothing to lose.
    d=$(fresh "$name.cleaned" langs.mkv hd.mkv)
    list="$d/.media_transcode/no-gain.list"
    "${run[@]}" -i "$d" "${common[@]}" --give-up-at 1 -y > "$work/cleaned1.log" 2>&1 || true
    passes "$name: without the flag, a cleaned file past the limit isn't used" test ! -e "$d/langs_shrunk.mkv"
    passes "$name: it's listed without 100%" grep -q 'langs\.mkv$' "$list"
    "${run[@]}" -i "$d" "${common[@]}" --give-up-at 1 -y > "$work/cleaned2.log" 2>&1 || true
    same "$name: without the flag, listed files are skipped" \
        "$(grep -c 'did not shrink enough on an earlier run' "$work/cleaned2.log")" "2"
    "${run[@]}" -i "$d" "${common[@]}" --give-up-at 1 --use-if-cleaned yes -n -y > "$work/cleaned3.log" 2>&1 || true
    passes "$name: a dry run says the flag applies" \
        grep -q 'Size  : used if smaller than the original, since 3 track(s) are left out' "$work/cleaned3.log"
    "${run[@]}" -i "$d" "${common[@]}" --give-up-at 1 --use-if-cleaned yes -y > "$work/cleaned4.log" 2>&1 || true
    passes "$name: with the flag, the listed file is tried again" grep -q 'Retry : did not shrink enough' "$work/cleaned4.log"
    same "$name: and used, without the extra tracks" "$(langs "$d/langs_shrunk.mkv" a 2>&1)" "eng,-"
    passes "$name: it's smaller than the original" \
        test "$(wc -c < "$d/langs_shrunk.mkv")" -lt "$(wc -c < "$d/langs.mkv")"
    passes "$name: the result says why" grep -q 'over 1%, used since 3 track(s) were left out' "$work/cleaned4.log"
    same "$name: a listed file with nothing to leave out stays skipped" \
        "$(grep -c 'did not shrink enough on an earlier run (see' "$work/cleaned4.log")" "1"
    passes "$name: and has no new file" test ! -e "$d/hd_shrunk.mkv"

    d=$(fresh "$name.replace" langs.mkv)
    was=$(wc -c < "$d/langs.mkv")
    "${run[@]}" -i "$d" "${common[@]}" --give-up-at 1 --use-if-cleaned yes --originals delete --output-suffix "" -y >/dev/null 2>&1 || true
    same "$name: with originals deleted, the new file takes its name" "$(langs "$d/langs.mkv" a)" "eng,-"
    passes "$name: and it's smaller" test "$(wc -c < "$d/langs.mkv")" -lt "$was"

    d=$(fresh "$name.notclean" langs.mkv hd.mkv)
    "${run[@]}" -i "$d" "${common[@]}" --give-up-at 1 --use-if-cleaned yes --audio-languages kor --subtitle-languages "" \
        -y > "$work/notclean.log" 2>&1 || true
    same "$name: with every track kept, the flag changes nothing" \
        "$(grep -c 'output hit 1% of the source size' "$work/notclean.log")" "2"

    # At this quality it grows to two or three times its size. Much more, and it
    # could reach the original's size before the check at 10% gets a look.
    d=$(fresh "$name.growfre" growfre.mkv)
    "${run[@]}" -i "$d" "${common[@]}" --quality 12 --use-if-cleaned yes -y > "$work/growfre.log" 2>&1 || true
    passes "$name: a cleaned file on track to grow is stopped early" grep -q 'on track to pass the source size' "$work/growfre.log"
    passes "$name: its original is kept" test -f "$d/growfre.mkv" -a ! -e "$d/growfre_shrunk.mkv"
    passes "$name: it's listed with 100%" grep -q 'growfre\.mkv.100%$' "$d/.media_transcode/no-gain.list"
    "${run[@]}" -i "$d" "${common[@]}" --quality 12 --use-if-cleaned yes -y > "$work/growfre2.log" 2>&1 || true
    passes "$name: so the flag doesn't try it twice" grep -q 'did not shrink enough on an earlier run' "$work/growfre2.log"
    "${run[@]}" -i "$d" "${common[@]}" --quality 12 -y > "$work/growfre3.log" 2>&1 || true
    passes "$name: nor does a run without the flag" grep -q 'did not shrink enough on an earlier run' "$work/growfre3.log"
    fails "$name: --use-if-cleaned takes only yes or no" "${run[@]}" -i "$d" --encoder cpu --use-if-cleaned maybe -n -y

    d=$(fresh "$name.dry" langs.mkv)
    passes "$name: a dry run succeeds" "${run[@]}" -i "$d" "${common[@]}" -n -y
    passes "$name: a dry run writes no file" test ! -e "$d/langs_shrunk.mkv"

    # Sizes for --larger-than. picked SIZE: the candidates line of a dry run
    picked() { "${run[@]}" -i "$work/sizes" --encoder cpu --larger-than "$1" -n -y 2>/dev/null | grep 'Candidates' || true; }
    for size in 500MB 500mb 500M 500MiB "500 MB"; do
        passes "$name: --larger-than $size picks only the file over it" \
            grep -q ' 1 file(s) larger than 500 MiB' <<< "$(picked "$size")"
    done
    passes "$name: --larger-than 499.5MB picks both" grep -q ' 2 file(s) larger than 499.5 MiB' <<< "$(picked 499.5MB)"
    passes "$name: a plain number is still GiB" grep -q ' 2 file(s) larger than 0.4 GiB' <<< "$(picked 0.4)"
    passes "$name: GB is the same as a plain number" grep -q ' 2 file(s) larger than 0.4 GiB' <<< "$(picked 0.4GB)"
    for size in MB 500KB 5x 5MBB "5 00" -5MB 1,5GB ""; do
        fails "$name: --larger-than \"$size\" is refused" "${run[@]}" -i "$d" --encoder cpu "--larger-than=$size" -n -y
    done

    d=$(fresh "$name.sd" hd.mkv)
    "${run[@]}" -i "$d" "${common[@]}" --larger-than 0.01MB --max-height 480 --give-up-at 0 -y >/dev/null 2>&1 || true
    same "$name: 1080p over a size in MB comes out at 480p" \
        "$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 "$d/hd_shrunk.mkv" 2>&1)" "854,480"
done

# --- Base script only -------------------------------------------------------
printf '\n## media_transcode.sh: HDR, stopping, profiles, old flags\n'

d=$(fresh hdr hdr.mkv)
bash "$base" -i "$d" "${common[@]}" --give-up-at 0 -y >/dev/null 2>&1 || true
if [ -f "$d/hdr_shrunk.mkv" ]; then
    same "HDR is tone mapped to BT.709" \
        "$(ffprobe -v error -select_streams v:0 -show_entries stream=color_transfer -of csv=p=0 "$d/hdr_shrunk.mkv")" "bt709"
else
    bad "HDR: no output file"
fi

# A plain kill stops a running encode within seconds and cleans up
d=$(fresh kill long.mkv)
( bash "$base" -i "$d" --larger-than 0 --max-height 0 --x265-preset slow --encoder cpu --give-up-at 0 -y \
    > "$work/kill.log" 2>&1 & printf '%s' "$!" > "$work/kill.pid" )
sleep 5
pid=$(cat "$work/kill.pid")
kill "$pid" 2>/dev/null || true
n=0
# Before kill ran the encode in the background, this took the rest of the
# file (99 seconds in testing); now it's ffmpeg flushing, a few seconds
while kill -0 "$pid" 2>/dev/null && [ "$n" -lt 60 ]; do sleep 1; n=$((n + 1)); done
passes "kill stops it within 30 seconds" test "$n" -lt 30
passes "kill says it was interrupted" grep -q 'Interrupted' "$work/kill.log"
same "kill leaves no new file behind" "$(find "$d" -name '*shrunk*' | wc -l | tr -d ' ')" "0"
passes "kill leaves the original" test -f "$d/long.mkv"

# Profiles
d=$(fresh prof langs.mkv)
passes "save a profile" bash "$base" -i "$d" --quality 20 --save-profile t -n -y
passes "edit it with a flag" bash "$base" --edit-profile t --quality 22
passes "the change is in the file" grep -qx 'QUALITY="22"' "$HOME/.config/media_transcode/t.conf"
passes "show marks it as changed" sh -c "bash '$base' --show-profile t | grep -q '^ \\* --quality *22'"
passes "edit it with a size in MB" bash "$base" --edit-profile t --larger-than "700 mib"
passes "the size is saved as MB" grep -qx 'LARGER_THAN="700MB"' "$HOME/.config/media_transcode/t.conf"
passes "a run reads it back" sh -c "bash '$base' -p t -n -y | grep -q 'larger than 700 MiB'"
passes "turn off keeping the default track" bash "$base" --edit-profile t --keep-default-audio off
passes "it's saved as no" grep -qx 'KEEP_DEFAULT_AUDIO="no"' "$HOME/.config/media_transcode/t.conf"
passes "turn on using cleaned files" bash "$base" --edit-profile t --use-if-cleaned on
passes "it's saved as yes" grep -qx 'USE_IF_CLEANED="yes"' "$HOME/.config/media_transcode/t.conf"
passes "edit it with a size in GB" bash "$base" --edit-profile t --larger-than 20GB
passes "the size is saved as a plain number" grep -qx 'LARGER_THAN="20"' "$HOME/.config/media_transcode/t.conf"
passes "list shows it" sh -c "bash '$base' --list-profiles | grep -q '^  t '"
fails "editing a missing profile fails" bash "$base" --edit-profile nope --quality 1
fails "remove without a terminal or --yes refuses" bash "$base" --remove-profile t </dev/null
passes "remove with --yes" bash "$base" --remove-profile t --yes
passes "the profile is gone" test ! -e "$HOME/.config/media_transcode/t.conf"

# Old flags still work, with a warning
d=$(fresh old langs.mkv)
passes "old -d and -m still run" bash "$base" -d "$d" -m 0 -n -y
passes "and warn about the new names" sh -c "bash '$base' -d '$d' -m 0 -n -y 2>&1 | grep -q 'is now --input-dir'"
passes "old -m takes MB too" sh -c "bash '$base' -i '$d' -m 1MB -n -y 2>/dev/null | grep -q 'larger than 1 MiB'"

printf '\n%s passed, %s failed\n' "$pass" "$failed"
[ "$failed" -eq 0 ]
