# media_transcode_podman

`media_transcode_podman` shrinks big video files to HEVC (H.265) in MKV, running ffmpeg from a podman image so GPU encoding works on distros whose own ffmpeg or Mesa leave HEVC out, like openSUSE. It's the same tool as `media_transcode`, with the same options, settings screen and profiles. The only difference is where ffmpeg comes from.

## Why a podman variant

On AMD, GPU HEVC encoding goes through Mesa's VA-API driver. Some distros build Mesa with H.264 and H.265 turned off, and ship an ffmpeg without the HEVC encoders. On those, `media_transcode` can only show `[not in this ffmpeg build]`. Your options there are a third-party repo, compiling Mesa and ffmpeg yourself, or a container that brings its own.

This variant takes the container route. Every ffmpeg and ffprobe call is a throwaway `podman run --rm` of `lscr.io/linuxserver/ffmpeg:latest`. That image compiles Mesa with every video codec turned on, plus x265, libplacebo and Vulkan. (Its libplacebo doesn't currently work for tone mapping, so HDR goes through zscale for now. See [Troubleshooting](#troubleshooting).) Your host's packages stay untouched. The container:

- gets your GPU (`/dev/dri`) and your `render`/`video` groups
- has no network
- sees only the folders it works on, mounted at the same paths as on the host
- is deleted as soon as ffmpeg exits

The image is pulled at the start of every run, so it stays current without you bumping anything.

How it sits next to `media_transcode`:

- Profiles live in `~/.config/media_transcode_podman/`. The first time it runs, it copies over any profiles you made with `media_transcode`, so they keep working. After that the two sets are separate.
- Logs go to `~/.local/state/media_transcode_podman/`.
- Both use the same lock folder inside the library (`.media_transcode/`), so you can run both on one library and they won't pick the same file.

## Prerequisites

- An AMD or Intel GPU. NVIDIA isn't supported in this variant, since its container access works differently. Use `media_transcode` with the system's ffmpeg there.
- podman and crun from your distro's repos
- Your user in the `render` and `video` groups
- bash 4.4 or newer

## Setup

I use openSUSE, so in my case it's zypper. Adapt the install lines to your system.

1. Install podman and crun. Rootless podman needs crun to pass your groups into the container:
   `sudo zypper in podman crun` (or `sudo apt install podman crun`, `sudo dnf install podman crun`, or whichever)
2. Check your groups: `id -nG`. It needs to list `render` and `video`.
3. If either is missing, add them, then log out and back in, since group changes only apply to new logins:
   `sudo usermod -aG render,video "$USER"`
4. Pull the image: `podman pull lscr.io/linuxserver/ffmpeg:latest`
5. Check that the GPU encodes HEVC inside the container. It should print `VAAPI_OK`:

   ```
   podman run --rm --device /dev/dri --group-add keep-groups \
     --entrypoint /usr/local/bin/ffmpeg lscr.io/linuxserver/ffmpeg:latest \
     -hide_banner -v error -init_hw_device vaapi=va:/dev/dri/renderD128 -filter_hw_device va \
     -f lavfi -i testsrc2=s=1280x720:d=5 -vf format=nv12,hwupload \
     -c:v hevc_vaapi -qp 20 -f null - && echo VAAPI_OK
   ```

5.5. If step 5 complains about `keep-groups`, podman is using runc. Check with `podman info --format '{{.Host.OCIRuntime.Name}}'`. To switch, put this in `~/.config/containers/containers.conf`:

   ```
   [engine]
   runtime = "crun"
   ```

6. Run `media_transcode_podman` with no options. It opens the settings screen. If you'd rather start from the command line, skip to [Profiles](#profiles).

Now ffmpeg runs from the container, encoding on your GPU, and everything else on the system stays as it was.

## How settings work

Settings come from four places, and later ones win:

1. Built-in defaults
2. A profile file
3. Flags on the command line
4. The settings screen

So `media_transcode_podman --profile movies --quality 23` uses everything from `movies` except the quality. With `--yes`, or when input isn't a terminal (cron, systemd), the settings screen is skipped and it starts right away.

Every setting is a flag, and every flag is a key in a profile file. The key is the flag in capitals with underscores: `--max-height 1080` is `MAX_HEIGHT="1080"`, and `--temp-dir /fast/tmp` is `TEMP_DIR="/fast/tmp"`.

Long options take a value either way, `--quality 22` or `--quality=22`. Short ones can be grouped, so `-ny` is `-n -y`. An empty value clears a setting from a profile: `--output-dir ""` puts new files next to the originals again.

## Options

### Which files

- `-i`, `--input-dir DIR`
  The folder to scan. Subfolders are included, hidden folders are skipped. Required.
- `--larger-than SIZE`
  Only files bigger than this. A plain number is GiB, and `MB` on the end makes it MiB: `15`, `1.5` or `700MB`. `0` means every file. Default `20`. Both count in 1024s, which is what most Linux file managers show: 15 GiB is about 16.1 GB. `M` and `MiB` work like `MB`, and `G`, `GB` and `GiB` are the same as a plain number.
- `--skip-codecs LIST`
  Leave files alone whose video is already in one of these codecs, comma separated. `hevc,av1` skips anything already HEVC or AV1, which is usually what you want for a second pass. `h265` and `x265` both mean `hevc`. Default: empty, so nothing is skipped by codec.
- `--extensions LIST`
  File types to look at. Spaces, commas and leading dots all work: `"mkv mp4"`, `mkv,mp4` and `".mkv .mp4"` are the same. Default `mkv mp4 m4v avi mov ts m2ts mts webm wmv mpg mpeg`.
- `--order ORDER`
  `path` (alphabetical), `largest` or `smallest` first. `largest` frees the most space soonest. Default `path`.
- `-l`, `--limit N`
  Stop after N files are done. Not saved in profiles. Handy for a test run: `--limit 1`.

### How to encode

- `-e`, `--encoder ENC`
  `vaapi` encodes on an AMD or Intel GPU (hevc_vaapi), and `cpu` uses libx265. `vaapi` is many times faster. `cpu` makes somewhat smaller files at the same quality and needs no GPU. Default `cpu`, so set this.
- `-q`, `--quality N`
  0 to 51, lower means better quality and bigger files. On `cpu` it's CRF, which spends bits where the picture needs them. On `vaapi` it's a fixed QP, because AMD's encoder through VA-API only does constant QP. The same number doesn't give the same result on each: QP 20 looks at least as good as CRF 20 but makes bigger files. A rough guide for 720p is `cpu` 20 to 22 and `vaapi` 20 to 25. Raising it by 6 roughly halves the file size. Default `15`.
- `--max-height N`
  Downscale anything taller than this, keeping the aspect ratio. `720` turns 1080p and 4K into 720p, `480` turns them into 480p. It goes by height alone, so a widescreen movie stored as 1920x800 comes out at 1152x480. Smaller files are never upscaled, and `0` keeps every file's resolution. Default `720`.
- `--bit-depth 8|10`
  8-bit plays everywhere. 10-bit bands less in dark scenes and gradients, at a small cost in size, and some older TVs and boxes can't play it. Default `8`.
- `--lossless-audio WHAT`
  What to do with lossless tracks (TrueHD, DTS-HD MA, FLAC, ALAC, PCM). `keep` copies them untouched. `eac3`, `aac` or `opus` re-encode them to that codec. Lossy tracks (AC-3, DTS core, AAC) are always copied as they are. Lossless tracks on a UHD disc can be 3 to 6 GB each, so this is often the biggest size lever after the video. Default `keep`.
- `--audio-languages LIST`
  Keep only audio tracks in these languages, comma separated: `eng`, or `eng,fre` for two. Two-letter codes and names work too (`en`, `english`). Tracks with no language tag (or `und`) are always kept, since plenty of discs don't tag them. If no track is in a listed language, all audio is kept, so you never end up with a silent file or one random track. `""` keeps every track. Default `eng`. Extra dubs and commentaries add up: on a disc with 11 audio tracks this can save more than the video re-encode.
- `--keep-default-audio yes|no`
  With `yes`, the track that plays by default is kept in any language, and stays the default, so a Japanese film with an English dub still starts in Japanese. That's the first track marked default, or the first audio track if none is. With `no`, only tracks in the listed languages or with no language tag are kept, so that film comes out in English only. If the default track gets left out, another one takes over as the default, a listed language before an untagged track. A file with no listed language but an untagged track keeps just the untagged one, which could be a commentary, so do a dry run (`-n`) first if you delete originals. All audio is kept only when the file would end up silent. In the settings screen it's part of "Languages". Default `yes`.
- `--subtitle-languages LIST`
  The same for subtitles, except that with no match the file gets no subtitles, apart from untagged ones. A default subtitle in another language isn't kept. Subtitles that weren't marked default in the original aren't in the new file either. `""` keeps every track. Default `eng`.
- `--give-up-at PCT`
  Stop and keep the original if the new file gets this big, as a percentage of the original's size. Two checks: the size is projected from progress at 10% and again at 25% of the way through, and the encode stops early if the projection reaches the limit; and ffmpeg is capped at the limit itself, for files that only grow later on. Either way the file goes on a no-gain list so later runs skip it. The projection needs at least a minute of encoded video, so files under about ten minutes only get the second check. `0` means never give up. Default `90`.
- `--use-if-cleaned yes|no`
  With `yes`, a file that loses at least one audio or subtitle track to `--audio-languages` or `--subtitle-languages` is used at any size below the original's, so one that lands at 91% without its nine dubs still replaces the original. Both checks above then go by the original's full size, and a new file that isn't smaller is never used. Files with nothing to leave out still go by `--give-up-at`. One small subtitle track is enough to count, so you can end up with a re-encoded video for a few percent of space. A dry run (`-n`) shows a `Size` line for every file it applies to. Files already on the no-gain list get one more try if it applies to them. It does nothing with `--give-up-at 0`. In the settings screen it's part of "Give up at". Default `no`.

### HDR sources

This covers HDR10, HDR10+, HLG, Dolby Vision and BT.2020 SDR.

- `--hdr WHAT`
  `tonemap` converts them to SDR BT.709, so they play right on any screen. `skip` leaves them alone and lists them in `_HDR_files_to_check.log` in the input folder. Default `tonemap`. If you want to keep HDR masters, use `skip`, ESPECIALLY WITH `--originals delete`: TONE MAPPED HDR ORIGINALS ARE GONE FOR GOOD.
- `--tonemap-backend B`
  `libplacebo` runs on the GPU through Vulkan. It's the best quality, and the only one that handles Dolby Vision profile 5. `zscale` runs on the CPU: slower, and it needs no GPU. `auto` tests libplacebo at start and falls back to zscale if it won't run, saying why. Default `auto`.
- `--tonemap-curve C`
  How HDR brightness is squeezed into SDR: `auto`, `bt.2390`, `spline`, `mobius`, `hable` or `reinhard`. `bt.2390` and `spline` need libplacebo. `auto` picks `bt.2390` on libplacebo and `mobius` on zscale, the two that keep whites brightest. In testing, libplacebo's own default curve and hable put normal white at about two thirds to three quarters brightness, which is why converted files often look dim. Default `auto`.

### Where files go

- `-o`, `--output-dir DIR`
  Write new files here, mirroring the input's subfolders. Default: next to the original.
- `--output-suffix TEXT`
  Added to new file names, so `Movie (2001).mkv` becomes `Movie (2001)_shrunk.mkv`. It can be empty, except when originals are kept next to the new files, since a new `.mkv` would then overwrite its original. Default `_shrunk`.
- `--originals WHAT`
  What happens to an original once its new file checks out (it reads back, and its length matches):
  - `keep` leaves it where it is
  - `archive` moves it to `--archive-dir`
  - `delete` removes it

  Default `keep`.
- `--archive-dir DIR`
  Where archived originals go, mirroring the input's subfolders. Giving this on the command line also sets `--originals archive`.
- `--temp-dir DIR`
  The new file is written here while it encodes, then moved into place when it's done and checked. Use it to keep half-written files out of a folder Plex or Jellyfin is watching, or to encode onto a faster disk. On the same filesystem as the output, the final move is instant. On another one, it's a copy.
- `--in-progress-dir DIR`
  The original is moved here while it encodes, so other programs (Plex, Sonarr) leave it alone, and moved back if the encode fails. Different from `--temp-dir`: that one holds the new file, this one holds the original.

### Advanced

- `--ffmpeg-container IMAGE`
  The podman image ffmpeg and ffprobe run from. It must have both at `/usr/local/bin`. Default `lscr.io/linuxserver/ffmpeg:latest`.
- `--vaapi-device DEV`
  The GPU to use. Only needed with more than one GPU. Default `/dev/dri/renderD128`.
- `--gpu-decode WHAT`
  `auto` decodes on the GPU too, and retries on the CPU if that fails. When it fails, the run prints ffmpeg's reason and keeps the log as `..._gpu_decode_failed.log`. `off` always decodes on the CPU. Default `auto`.
- `--x265-preset P`
  For `--encoder cpu`: `ultrafast` to `placebo`. Slower presets make smaller files at the same quality. Default `slow`.
- `--x265-params P`
  Extra libx265 options, colon separated. The default is tuned to keep film grain. `""` uses x265's own defaults.
- `--nvenc-preset P`
  Only used by `--encoder nvidia`, which this variant doesn't support.
- `--nice N`
  CPU priority for ffmpeg, from 0 (normal) to 19 (lowest), applied inside the container. Default `10`, so the desktop stays responsive.

### Profiles and running

- `-p`, `--profile NAME|FILE`
  Load a profile by name from `~/.config/media_transcode_podman/`, or any `.conf` file by path. `default.conf` loads by itself when no `--profile` is given.
- `--save-profile NAME`
  Save the settings from this command line, after any profile it loaded, as profile NAME. Then carry on.
- `--list-profiles`
  List saved profiles and the folder each one scans.
- `--show-profile NAME`
  Print every setting in a profile as a flag, with `*` where it differs from the default.
- `--edit-profile NAME`
  Change a saved profile. With setting flags it changes those and saves. With none it opens the settings screen on the profile, and Enter saves. `-n` shows the changes without saving. Nothing gets encoded either way. See [Change one](#change-one).
- `--remove-profile NAME`
  Remove a profile. Asks first, unless `--yes` is given.
- `-n`, `--dry-run`
  List what would be done and change nothing.
- `-y`, `--yes`
  Start right away, no settings screen.
- `-h`, `--help` and `-V`, `--version`

## Profiles

A profile is a saved set of settings, one `KEY="value"` per line, in `~/.config/media_transcode_podman/NAME.conf`. Keep one per library or job, then run each with a short command.

### Make one from the command line

Give the settings once, add `--save-profile`, and do a dry run so nothing changes yet:

```
media_transcode_podman \
  --input-dir /mnt/media/tmpplex/Movies \
  --larger-than 15 \
  --max-height 720 \
  --encoder vaapi \
  --quality 20 \
  --lossless-audio keep \
  --temp-dir /mnt/media/tmpplex/Transcoding/shrinking \
  --originals delete \
  --save-profile movies --dry-run --yes
```

That writes `~/.config/media_transcode_podman/movies.conf`:

```
INPUT_DIR="/mnt/media/tmpplex/Movies"
LARGER_THAN="15"
ENCODER="vaapi"
QUALITY="20"
MAX_HEIGHT="720"
LOSSLESS_AUDIO="keep"
ORIGINALS="delete"
TEMP_DIR="/mnt/media/tmpplex/Transcoding/shrinking"
...
```

Every setting gets written, defaults included, so the file always says exactly what will happen.

### Make one in the settings screen

`media_transcode_podman` opens the screen. Change items by number, press `s`, and type a name.

The screen's bottom line has all the profile jobs:

```
  Profiles: l load   e edit   s save   r remove
```

- `l` lists your profiles, numbered, and loads the one you pick by number or name. It replaces everything on screen, flags you gave on the command line included, so Enter then runs exactly that profile.
- `e` does the same, then opens it for editing. Enter saves it back and returns to the screen, and `q` returns without saving (asking first if you changed something).
- `s` saves what's on screen under a name you type. It offers the current profile's name.
- `r` removes a profile, after asking.

### See what's saved

```
media_transcode_podman --list-profiles
media_transcode_podman --show-profile movies
```

`--list-profiles` prints each profile and the folder it scans. `--show-profile` prints every setting in that profile as the flag you'd type, with `*` next to the ones that differ from the built-in default.

### Change one

From the command line, give the settings to change. It shows what changed, saves, and exits without running anything:

```
media_transcode_podman --edit-profile movies --quality 22 --skip-codecs hevc,av1
```

```
  --skip-codecs          (empty) -> hevc,av1
  --quality              20 -> 22
Saved profile 'movies'.
```

Add `-n` to see the changes without saving them. Clearing a setting works with an empty value: `--edit-profile movies --temp-dir ""`.

In the settings screen, give just the name:

```
media_transcode_podman --edit-profile movies
```

The screen opens on that profile, with `editing profile: movies` at the top. Change items by number, then press Enter to save back to `movies`. Nothing gets encoded. `q` quits without saving, and asks first if you changed something. It's the same editor as `e` in the settings screen, except it exits when you're done. If a setting would stop a run, for example a folder on a drive that isn't mounted right now, it's listed and you can save anyway.

### Base a new profile on an existing one

`--save-profile` saves whatever the profile plus your flags add up to, so this copies `movies` with a different folder and threshold:

```
media_transcode_podman -p movies --input-dir /mnt/media/tmpplex/TV --larger-than 4 \
  --save-profile tv --dry-run --yes
```

Or copy the file and edit it in any text editor:

```
cp ~/.config/media_transcode_podman/movies.conf ~/.config/media_transcode_podman/tv.conf
nano ~/.config/media_transcode_podman/tv.conf    # or whichever editor you prefer
```

### Example set

Four profiles for four jobs:

`movies.conf`: Blu-ray and UHD remuxes down to 720p, originals deleted.

```
INPUT_DIR="/mnt/media/tmpplex/Movies"
LARGER_THAN="15"
ENCODER="vaapi"
QUALITY="20"
MAX_HEIGHT="720"
LOSSLESS_AUDIO="keep"
TEMP_DIR="/mnt/media/tmpplex/Transcoding/shrinking"
ORIGINALS="delete"
ORDER="largest"
```

`tv.conf`: TV episodes kept at 1080p, lossless audio re-encoded to EAC3, originals archived to a second drive instead of deleted.

```
INPUT_DIR="/mnt/media/tmpplex/TV"
LARGER_THAN="4"
ENCODER="vaapi"
QUALITY="22"
MAX_HEIGHT="1080"
LOSSLESS_AUDIO="eac3"
SKIP_CODECS="hevc,av1"
ORIGINALS="archive"
ARCHIVE_DIR="/mnt/backup/tv_originals"
```

`uhd_keep_hdr.conf`: the movies settings, but HDR files are left alone, so no HDR master gets deleted.

```
INPUT_DIR="/mnt/media/tmpplex/Movies"
LARGER_THAN="15"
ENCODER="vaapi"
QUALITY="20"
MAX_HEIGHT="720"
HDR="skip"
TEMP_DIR="/mnt/media/tmpplex/Transcoding/shrinking"
ORIGINALS="delete"
```

`sd.conf`: 1080p files of just under 1 GB each, down to 480p. Originals are kept, so you can compare before deleting anything.

```
INPUT_DIR="/mnt/media/tmpplex/Shows"
LARGER_THAN="700MB"
ENCODER="vaapi"
QUALITY="22"
MAX_HEIGHT="480"
ORIGINALS="keep"
```

A file only needs the keys that differ from the defaults. Anything left out uses the built-in default (see [Options](#options)).

### Run them

One profile:

```
media_transcode_podman -p movies --yes
```

One profile with a one-off change, leaving the file alone:

```
media_transcode_podman -p movies --limit 3 --originals keep --yes
```

Several in a row:

```
for p in movies tv; do media_transcode_podman -p "$p" --yes; done
```

Every night at 1:30 from cron (`crontab -e`). With no terminal, `--yes` is implied, but it's clearer to say it:

```
30 1 * * * /usr/local/bin/media_transcode_podman -p movies --yes >> "$HOME/.local/state/media_transcode_podman/cron.log" 2>&1
```

Two things cron needs that a terminal doesn't:

- **The full path.** Cron's PATH is short, so use what `command -v media_transcode_podman` prints. That's `/usr/local/bin/...` for a system install, `~/.local/bin/...` for `funcupdate -u`.
- **Lingering.** Rootless podman needs a user session, which cron doesn't have while you're logged out. Run `loginctl enable-linger "$USER"` once to fix that.

Remove one. It asks first, unless you add `--yes`:

```
media_transcode_podman --remove-profile uhd_keep_hdr
```

Rename one by copying it under the new name, then removing the old one:

```
media_transcode_podman -p tv --save-profile shows --dry-run --yes
media_transcode_podman --remove-profile tv
```

Make one the default by saving it as `default`. A plain `media_transcode_podman` then opens with it loaded:

```
media_transcode_podman -p movies --save-profile default --dry-run --yes
```

## A first run

Before letting it delete originals across a whole library, encode one file and look at it:

```
media_transcode_podman -p movies --originals keep --limit 1 --yes
```

Play the `_shrunk.mkv` and check its size. If it looks right, delete that original by hand (the next run skips the movie, since its `_shrunk.mkv` exists), then start the real run. A long run belongs in tmux or screen, so closing the terminal doesn't stop it:

```
tmux new -s shrink
media_transcode_podman -p movies --yes
```

Detach with Ctrl+b then d, come back with `tmux attach -t shrink`.

## During a run

- Ctrl+C stops right away. The half-written file is deleted, and an original in the in-progress folder is put back.
- `kill <pid>` does the same as Ctrl+C, from another terminal or a script. It takes a few seconds, while ffmpeg closes the file. The pid is in the header, next to "Stop now".
- `kill -USR1 <pid>` finishes the current file, then stops. Same pid, shown next to "Stop cleanly".
- Run the same command again to carry on. Finished files are skipped.

## Files it creates

- `~/.config/media_transcode_podman/*.conf`: profiles
- `~/.local/state/media_transcode_podman/transcode.log`: one line per file, per run
- `~/.local/state/media_transcode_podman/ffmpeg-logs/`: ffmpeg's output for files that failed, and for files where GPU decode failed (`..._gpu_decode_failed.log`)
- `<input dir>/.media_transcode/`: per-file locks and the no-gain list. Delete a file's lines from `no-gain.list` to try it again. `100%` after a name means the new file wasn't smaller than the original, so `--use-if-cleaned` won't retry it.
- `<input dir>/_HDR_files_to_check.log`: HDR files skipped with `--hdr skip`

## Troubleshooting

- **Setup step 5 doesn't print `VAAPI_OK`.** Check `id -nG` for `render` and `video`, then that `ls -l /dev/dri` shows `renderD128`. If the error mentions `keep-groups`, see step 5.5.
- **"GPU decode failed: ..." on every file.** The encode still runs on the GPU, only decoding moved to the CPU. "Impossible to convert between the formats supported by the filter 'Parsed_scale_vaapi_0' and the filter 'auto_scale_0'" was a bug with newer ffmpeg, fixed in this version. For 1080p that's barely slower. For 4K HEVC it costs more. The reason is printed, and the log is kept in `ffmpeg-logs/`. Send that log along if you want it looked into. `--gpu-decode off` skips the attempt.
- **"libplacebo is not usable (on its own: No `vkGetInstanceProcAddr` ...; with ffmpeg's Vulkan device: ... Invalid argument)".** This is the linuxserver image as of December 2026, not your setup. Its libplacebo (7.360.1) was built without linking the Vulkan loader, so it can't start Vulkan by itself. It's also older than API 365, which the image's ffmpeg needs before it can share its own Vulkan device. HDR then goes through zscale on the CPU. The frame is downscaled first, so the tone mapping itself runs at the output size, but it's still slower than libplacebo. Once the image ships libplacebo 7.365 or newer (7.387 is out), the start-up test passes on its own, since the image is pulled every run. You can check the version with `podman run --rm --entrypoint /usr/local/bin/ffmpeg lscr.io/linuxserver/ffmpeg:latest -hide_banner -v verbose -init_hw_device vulkan=vk -filter_hw_device vk -f lavfi -i testsrc -vf libplacebo -frames:v 1 -f null - 2>&1 | grep "Initialized libplacebo"`. Any other reason in the message usually means the container can't reach Vulkan through `/dev/dri`, so check setup step 5.
- **"[not in this ffmpeg build]" next to the encoder.** The image failed to start or is missing that encoder. Run `podman run --rm --entrypoint /usr/local/bin/ffmpeg lscr.io/linuxserver/ffmpeg:latest -hide_banner -encoders | grep hevc`.
- **Files come out bigger than expected.** Raise `--quality` by 2 or 3, and consider `--lossless-audio eac3`. `--give-up-at` already stops files that won't shrink.
- **"Not worth it" on a file with a lot of extra tracks.** The new file came out smaller, but not by enough. `--use-if-cleaned yes` uses it anyway.
- **Run with sudo, and your profiles are gone.** Profiles live in the home folder of whoever runs it, and under sudo that's `/root`. Run it as your user.

Tradeoffs worth knowing: each ffmpeg call starts a container, which adds about a second. That's nothing next to an encode, but it adds up on a dry run over thousands of files. The pull at start needs the registry. If it can't be reached, the copy on disk is used, with a warning.
