# Maintenance

What to check every couple of months to keep these scripts working, and how to update them. Plan on 20 to 30 minutes.

## Prerequisites

- A clone of the repo: `git clone https://github.com/NullAngst/shell_functions.git`
- `shellcheck`. I use apt, so in my case `sudo apt install shellcheck`. It depends on your system.
- `zsh`, for checking the zshrc.
- `ffmpeg`, `gpg` and `zstd` or `7z` for the smoke tests in step 3. Skip the tests for whatever you don't have.

## 1. Lint everything

1. Step into the clone and pull: `cd shell_functions && git pull`
2. Run shellcheck on every script and the tests: `shellcheck ./*.sh tests/*.sh`, since every one of them has to pass with no output at all, notes included. GitHub Actions runs the same line on every push to main and every pull request (`.github/workflows/checks.yml`), so a red check on a PR usually means this step.
3. Run it on the bash config too: `shellcheck -s bash bashrc`
4. Syntax-check the zsh config: `zsh -n zshrc`

CI runs 3 and 4 as well.

A new shellcheck release sometimes adds checks. Fix what it finds rather than adding a disable comment, unless the code is right and shellcheck can't tell (trap handlers, jq filters in single quotes). Every existing disable has a comment saying why. Trap handlers carry both `SC2317` and `SC2329`, since shellcheck 0.9 and 0.10+ report the same thing under different codes.

## 2. Check the house rules still hold

These greps should print nothing. Anything they find is a regression.

1. No echo: `grep -nE '(^|[^a-z_-])echo( |$)' *.sh`
2. No GNU-only flags: `grep -nE 'sed -i|grep -[a-zA-Z]*P|readlink -f|date -d|-printf|stat -c|xargs -r|grep -m|sort -z|mktemp -[pt]|df -B|realpath -m' *.sh | grep -v '^[^:]*:[0-9]*: *#'`
3. No GNU `\|` alternation in sed or grep patterns: `grep -n '\\|' *.sh | grep -v '^[^:]*:[0-9]*: *#'`
4. No bash-only root check: `grep -n 'EUID' *.sh`
5. No variables in printf format strings: `grep -nE 'printf "[^"]*\$' *.sh`
6. No eval or getopt: `grep -nwE 'eval|getopt' *.sh | grep -v '^[^:]*:[0-9]*: *#'`
7. Every script in strict mode: `grep -L 'set -euo pipefail' *.sh`
8. No hyphens in script names: `find . -maxdepth 1 -name '*-*.sh'`
9. Python never picks up modules from the current folder: `grep -n 'python3' *.sh | grep -E 'python3 (-|-c)( |$)'`. It has to be `python3 -I -`.
10. Every script that uses `cd` drops CDPATH first: `for f in $(grep -lE '(^|[ (])cd (-P )?--' *.sh); do grep -q 'unset CDPATH' "$f" || printf '%s\n' "$f"; done`

These don't grep well, so read new code for them:

- `[[ ]]` only where it does pattern matching (`==` with a glob, or `=~`), plain tests use `[ ]`.
- `(( ))` only for `for` loops, with `$(( ))` inside `[ ]` for everything else.
- A number someone typed goes through `$((10#$n))` before any arithmetic, or 08 and 09 stop the script as broken octal numbers.
- "Does this path exist" before writing to it needs `[ -e "$p" ] || [ -L "$p" ]`. `-e` alone says no to a symlink that leads nowhere, and the write then goes through it.
- A file name handed to rsync, tar or ffmpeg can hold a colon, which all three can read as a host or a protocol. A `./` in front settles it.

## 3. Smoke test the cheap ones

None of these change anything outside a temp directory. Run them with `bash`, since files uploaded through the GitHub web UI lose their executable bit.

1. `bash decode.sh 'SGVsbG8='` should print `Hello` on the first line
2. `bash ffile.sh /bin/sh | head -20` should show the IDENTITY and STAT sections
3. `bash funchelp.sh` should list every `.sh` file in the repo. If you added or renamed a script, update it there and in the README too.
4. `bash media_transcode.sh --help` should print usage, and `bash media_transcode.sh --bogus` should fail with "Unknown option". Same for `media_transcode_podman.sh`.
5. `for f in *.sh; do bash "$f" -h >/dev/null 2>&1 || printf '%s\n' "$f"; done` should only list scripts whose required tool you don't have installed (screen, ufw, rsync), plus `audio_convert_functions.sh`, which only answers to 2mp3, 2flac or 2ogg
6. Make a temp dir with a zip inside a folder inside a tar.gz and run `bash unpack.sh -n` on it, then without `-n`. The zip should come out too.
6.5. Make a temp dir with two subfolders that each hold an `ep1.mkv`, plus a file with no extension and a `.tar.gz`. Run `bash sort_by_type.sh -n` on it, then `bash sort_by_type.sh -r`. You should get `Video/mkv/ep1.mkv` and `Video/mkv/ep1_1.mkv`, the extensionless file in `Text/no_ext` (or `Other/no_ext` without `file`), the tarball in `Archives/tar.gz`, and the subfolders gone. A second run should report `moved 0 file(s)`.
7. Make a short clip with `ffmpeg -f lavfi -i testsrc -f lavfi -i sine -t 3 -c:v libx264 -c:a flac clip.mkv`, then run `bash media_transcode.sh -i . --larger-than 0 --max-height 0 --give-up-at 0 -y` on its folder. Run it once more with an old flag, `bash media_transcode.sh -d . -m 0 -n -y`: it should warn that `-d` is now `--input-dir` and still do the dry run.
7.5. For the HDR path, add a PQ clip to the same folder: `ffmpeg -f lavfi -i testsrc2=s=1920x1080:d=3 -vf format=yuv420p10le -c:v libx265 -x265-params colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc hdr.mkv`. Run step 7 again, once plain and once with `--tonemap-backend zscale`. The header should name the backend, the file should show an `HDR :` line, and `ffprobe -v error -show_streams hdr_shrunk.mkv | grep color_` should say bt709 for transfer, primaries and space. On a machine without a working GPU, libplacebo fails its start-up test and the run says so and falls back to zscale; that's expected.
7.6. On a machine with podman and an AMD or Intel GPU, run step 5 of the setup in `media_transcode_podman_README.md` (it should print `VAAPI_OK`), then `bash media_transcode_podman.sh -i . --larger-than 0 --encoder vaapi --give-up-at 0 -y` on the step 7 folder. The header should say `ffmpeg : from podman image ...`.
7.7. Profile commands, with a scratch home so your real profiles aren't touched: `HOME=$(mktemp -d) bash media_transcode.sh -i . --save-profile t -n -y`, then with the same `HOME`: `--edit-profile t --quality 22` should print `--quality 15 -> 22`, `--show-profile t` should mark it with `*`, `--list-profiles` should list `t`, and `--remove-profile t --yes` should remove it. Then run with no arguments in a terminal: the bottom line should read `Profiles: l load   e edit   s save   r remove`.
7.75. media_transcode: `bash tests/media_transcode_test.sh`. It makes its own clips and its own throwaway home, takes about a minute, and should end with `0 failed`. Without ffmpeg and libx265 it skips itself; CI runs it with `MT_REQUIRE=1`, which turns that into a failure. It runs the podman variant through a stand-in podman, so it can't check the image, the GPU or the newer ffmpeg in it. Steps 7.5 to 7.7 still cover those by hand.
7.76. The smaller commands: `bash tests/small_tools_test.sh` runs cleandir, vcp, vmv, scrmgr, the shred scripts, moveav, sort_by_type, decode, ffile, the encrypt scripts, unpack, 2flac and `funcupdate -u` on files in a temp folder. `bash tests/functions_test.sh` covers what can't be run start to finish: functions out of pw_manager, ripcd, use_my_zsh and system_update, and the prompts from both rc files. Both should end with `0 failed`. The first one skips parts whose tools you don't have; CI runs it with `ST_REQUIRE=1`, which turns that into a failure.
7.77. tmphost: `bash tests/tmphost_test.sh`. It works on a copy of the script pointed at a hosts file in a temp folder, so your real one isn't touched, and it should end with `0 failed`. It needs `script` (util-linux) for the part that waits for Enter and skips that without it; CI runs it with `TH_REQUIRE=1`, which turns that into a failure. It uses a stand-in browser, so also run `bash tmphost.sh -b example.com 127.0.0.1` on a desktop: a window should open and fail to connect. If it shows the real example.com, the browser dropped the option, see below.
7.8. AppImageContain: `bash tests/appimage_contain_test.sh`. It makes its own throwaway home, so your real containers aren't touched, and it should end with `0 failed`. It needs `bwrap`, `mksquashfs` and `unsquashfs` for the sandbox half and `dbus-daemon`, `dbus-send` and `xdg-dbus-proxy` for the D-Bus part; without them it says `skip` for those parts. CI runs it with `AIC_REQUIRE_SANDBOX=1`, which turns a skip into a failure. What it can't check is the desktop, so with a real game container also check, every few months:
   - picture and sound come up, and a controller works with `profile=gaming`
   - with `dbus=on`, the screen doesn't dim during a long stretch of controller-only play
   - `-m` puts it in the applications menu with its icon, and it launches from there
8. `sudo bash system_update.sh` on one machine, since package manager flags drift (see below)

For `pw_manager`, the test above covers the functions but not the screens. Make a throwaway vault in a temp directory, add an entry, save, reopen it, export to CSV and import that CSV into a second vault. That covers every gpg and tar path in it.

## 4. Things that change upstream

Check these against current docs when something breaks, or once or twice a year anyway.

- Package managers (`system_update`, `use_my_zsh`): dnf5 replacing dnf on Fedora, zypper on Leap vs Tumbleweed, `transactional-update` on MicroOS/Aeon/Kalpa, `pacman -Sc` prompts, yay/paru flags, `xbps-remove -Oo`, `apk cache clean`, `eopkg` subcommand names, `emerge --ask=n`. A new distro family means a new branch in both scripts.
- MusicBrainz and the Cover Art Archive (`ripcd`): the `discid` lookup URL, the `inc=` list (composers need `work-rels`, `recording-level-rels`, `work-level-rels` and `artist-rels`), the JSON field names (`artist-credit`, `media`, `track-count`, `cover-art-archive`, `relations`, `target-type`), and the thumbnail keys (`1200`, `large`). MusicBrainz also wants a real User-Agent with a contact URL; that's `USER_AGENT` at the top of `ripcd.sh`.
- ffmpeg (`media_transcode`, `2mp3`/`2flac`/`2ogg`): NVENC preset names (`p1` to `p7`), `-rc vbr -cq`, VAAPI filter names (`scale_vaapi`, `hwupload`), and x265 parameter names in `X265_PARAMS`. `media_transcode` reads `ffmpeg -encoders` and `-filters` at start, so a missing encoder shows up as a validation error rather than a crash.
- ffmpeg HDR handling (`media_transcode`): the `libplacebo` option names (`colorspace`, `color_primaries`, `color_trc`, `range`, `format`, `tonemapping` and its curve names), `zscale` input names (`tin`, `min`, `pin`, `rin` and values like `smpte2084`, `bt2020nc`), the `tonemap` curve names, and the type names in the `sidedata` filter. Those type names are read from `ffmpeg -h filter=sidedata` at start, so new ones (DOVI_RPU_BUFFER and DOVI_METADATA only show up in newer builds) get picked up without a code change. Two behaviours to watch: ffmpeg 6.1 copies the source's HDR stream metadata onto an output encoded through `-vf`, which is why converted files go through `-filter_complex`, and newer libx265 builds take a `-dolbyvision` option the script turns off when it exists. If a new ffmpeg starts leaving HDR metadata on converted files anyway, the verify step fails those files and keeps the originals, so nothing is lost, but every HDR file will fail until the cause is found.

- bubblewrap and AppImage (`AppImageContain`): it needs bwrap 0.5 or newer for `--clearenv` and `--perms`; check `bwrap --help` if an option ever gets renamed. The AppImage runtime still puts the squashfs image right after the ELF section headers, and the script finds it the same way the runtime does. If a new runtime changes that, or more AppImages switch to DwarFS, unpacking falls back to the sandboxed `--appimage-extract` and says so. `unsquashfs -o` (offset) has been there since squashfs-tools 4.4. Socket names it looks for: `$WAYLAND_DISPLAY`, `/tmp/.X11-unix`, `$XDG_RUNTIME_DIR/pipewire-0` and `$XDG_RUNTIME_DIR/pulse/native`. If games lose sound or picture after a desktop update, check those first. If `/etc/resolv.conf` stops being a symlink or points somewhere new, DNS inside breaks while the network itself works.
- xdg-dbus-proxy (`AppImageContain` with `dbus=on`): it relies on `--filter`, `--talk=NAME` and `--fd=FD` (the proxy writes one byte when ready and exits when that pipe closes), and on bwrap's `--sync-fd`. The services it lets through are `DBUS_TALK` at the top of the script: `org.freedesktop.ScreenSaver` and `org.freedesktop.Notifications`. If KDE or GNOME moves screen-awake requests to another name, games will start dimming again, and that list is the place to fix it.
- GitHub Actions (`.github/workflows/checks.yml`): the runner's Ubuntu blocks bwrap's user namespaces through AppArmor, and the workflow lifts that with `sysctl kernel.apparmor_restrict_unprivileged_userns=0`. If a newer runner image renames that setting, the sandbox tests fail with a uid map error. It uses `actions/checkout@v5`; bump the major version when GitHub deprecates it.
- MusicBrainz cover art (`ripcd`): only JPEG, PNG and GIF count as a picture (`is_picture`), since flac refuses to encode with anything else. If covers stop showing up, check what format the archive serves now.
- The linuxserver ffmpeg image (`media_transcode_podman`): check the [Dockerfile](https://github.com/linuxserver/docker-ffmpeg/blob/master/Dockerfile) still builds Mesa with `-Dvideo-codecs=all`, and that ffmpeg and ffprobe are still at `/usr/local/bin`. The script calls those paths directly and skips the image's entrypoint, since that entrypoint prints to stdout (breaking progress and ffprobe parsing) and switches users by file owner, which goes wrong under rootless podman. Each run pulls the image, and old layers pile up, so `podman image prune -f` now and then.

- Chromium (`tmphost -b`): it relies on `--host-resolver-rules`, and on `--user-data-dir` giving a window of its own. A browser that drops an option ignores it without a word, so the step 7.77 check is the only way to notice. New browser command names go in `BROWSERS` at the top of the script. If Firefox ever gets a launch option for mapping a host, it can join.
- GnuPG (`pw_manager`, `file_encrypt`, `folder_encrypt`): the `--s2k-*` options and `--pinentry-mode loopback`. If gpg ever changes its defaults, existing vaults still open, since gpg reads the parameters from the file itself.
- kitty themes: the prompt palettes in `zshrc` and `bashrc` are copied from [NullAngst/kitty-themes](https://github.com/NullAngst/kitty-themes). If a theme there changes color or a new one shows up, update the `_prompt_palette` lines in both files (accent = cursor, white = foreground, black = background, red/green/blue = color1/color2/color4, gray = color8), the theme list in `use_my_zsh.sh`, and the README.
- The raw GitHub URL in `use_my_zsh.sh` (`ZSHRC_URL`) and the clone URL in `funcupdate.sh` (`REPO_URL`) assume the repo stays at NullAngst/shell_functions with `main` as the default branch.

## 5. Old-name migrations

`pw_manager`, `media_transcode`, `ripcd` and `funcupdate` each move files from their old hyphenated names on first run. Once you're sure every machine has run the new versions (give it a few months), the `OLD_*` variables and the `migrate_dir` / `init_config_dir` / old-lib-dir cleanup code can go. Leave them in until then, since removing them strands anyone who updates late.

`media_transcode.sh` and `media_transcode_podman.sh` are the same script apart from where ffmpeg comes from, so a fix to one belongs in the other. `diff media_transcode.sh media_transcode_podman.sh` should only show: the header comment, `FFMPEG_CONTAINER`, the config and log folder names, `adopt_base_profiles` in place of the config/log `migrate_dir` calls, the help intro and `--ffmpeg-container` text, `container_mounts`, `build_ff_cmds`, `prepare_container`, `detect_ffmpeg`, the container checks in `validate_settings`, the menu's title, Advanced line and image prompt, and the header's `ffmpeg :` line. Anything else showing up there is drift; copy the change across.

`media_transcode` 12 also still takes its pre-12 flags and profile keys. Before dropping those, grep your crontabs, systemd units and `~/.config/media_transcode/*.conf` on every machine for the old names (`SCAN_DIR`, `MIN_SIZE_GB`, `MAX_OUTPUT_PCT`, `SCRATCH_DIR`, `WIP_DIR`, `HW_DECODE`, `HDR_MODE`, `AUDIO`, `--max-ratio`, `--wip` and so on, the README has the full table). When nothing turns up, delete `OLD_FLAGS`, `OLD_SHORT`, the old-key cases in `set_setting`, `fold_legacy_audio` and the `audio`/`audio-codec`/`set` cases in `parse_args`.

## 6. Updating

1. Make the change on a branch.
2. Repeat steps 1 through 3 above.
3. Bump the version where a script has one (`VERSION` in `media_transcode.sh` and `media_transcode_podman.sh`, which move together, `SCRIPT_REVISION` in `ripcd.sh`). A release bumps the minor number, no patch numbers.
4. Add an entry at the top of `CHANGELOG.md` in the [Better Changelogs](https://github.com/NullAngst/Better_Changelogs) format.
5. Push, then `funcupdate` (or `funcupdate -u`) on the machines that use it.

Now the scripts are linted, tested, and current with upstream, and everything is working as it should be.
