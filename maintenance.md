# Maintenance

How to check these scripts every couple of months, and how to update them. Plan on 20 to 30 minutes.

Last checked: not yet

## What can go stale

Check these against current docs when something breaks, or once or twice a year anyway.

- Package managers (`system_update`, `use_my_zsh`): dnf5 replacing dnf on Fedora, zypper on Leap vs Tumbleweed, `transactional-update` on MicroOS/Aeon/Kalpa, `pacman -Sc` prompts, yay/paru flags, `xbps-remove -Oo`, `apk cache clean`, `eopkg` subcommand names, `emerge --ask=n`. When one changes, updates stop on that distro. A new distro family means a new branch in both scripts.
- MusicBrainz and the Cover Art Archive (`ripcd`): the `discid` lookup URL, the `inc=` list (composers need `work-rels`, `recording-level-rels`, `work-level-rels` and `artist-rels`), the JSON field names (`artist-credit`, `media`, `track-count`, `cover-art-archive`, `relations`, `target-type`), and the thumbnail keys (`1200`, `large`). When one changes, rips lose their tags or covers. MusicBrainz also wants a real User-Agent with a contact URL; that's `USER_AGENT` at the top of `ripcd.sh`. Only JPEG, PNG and GIF count as a picture (`is_picture`), since flac refuses to encode with anything else.
- ffmpeg (`media_transcode`, `2mp3`/`2flac`/`2ogg`): NVENC preset names (`p1` to `p7`), `-rc vbr -cq`, VAAPI filter names (`scale_vaapi`, `hwupload`), and x265 parameter names in `X265_PARAMS`. `media_transcode` reads `ffmpeg -encoders` and `-filters` at start, so a missing encoder shows up as a validation error rather than a crash. It also counts on ffmpeg carrying each track's default flag over by itself, and on `-disposition` taking `+default` to add to those flags. If that changes, files start in the wrong language or with subtitles on, and `tests/media_transcode_test.sh` fails. The progress line and the early stop read `frame`, `out_time_us`, `total_size` and `speed` from ffmpeg's `-progress` output. ffmpeg 7.0 and 8.0 report the time of the track that's furthest behind there, so `progress_meter` switches to counting frames when the time stands still. If a new version changes what those mean, good files get rejected as too big, and the same tests fail.
- ffmpeg HDR handling (`media_transcode`): the `libplacebo` option names (`colorspace`, `color_primaries`, `color_trc`, `range`, `format`, `tonemapping` and its curve names), `zscale` input names (`tin`, `min`, `pin`, `rin` and values like `smpte2084`, `bt2020nc`), the `tonemap` curve names, and the type names in the `sidedata` filter. Those type names are read from `ffmpeg -h filter=sidedata` at start, so new ones (DOVI_RPU_BUFFER and DOVI_METADATA only show up in newer builds) get picked up without a code change. Two behaviours to watch: ffmpeg 6.1 copies the source's HDR stream metadata onto an output encoded through `-vf`, which is why converted files go through `-filter_complex`, and newer libx265 builds take a `-dolbyvision` option the script turns off when it exists.
- The linuxserver ffmpeg image (`media_transcode_podman`): check the [Dockerfile](https://github.com/linuxserver/docker-ffmpeg/blob/master/Dockerfile) still builds Mesa with `-Dvideo-codecs=all`, and that ffmpeg and ffprobe are still at `/usr/local/bin`. The script calls those paths directly and skips the image's entrypoint, since that entrypoint prints to stdout (breaking progress and ffprobe parsing) and switches users by file owner, which goes wrong under rootless podman.
- zpaq and bzip3 (`pack`, `unpack`): zpaq 7.15 is from 2016 and every archive carries its own unpacking code, so old ones stay readable. Check that your distro still packages it. `unpack` reads the file names out of `zpaq l` and refuses `../`, so if that output ever changes, look there first. bzip3 is younger, and a release that changes its format would be in its release notes. The RAM and block numbers at the top of `pack.sh` are measured: 900 MiB per zpaq thread, 1300 per xz thread, 5 times the block for bzip3. If [kanzi](https://github.com/flanglet/kanzi-cpp) ever gets packaged, it's worth a look: 2% bigger than zpaq and almost three times as fast.
- bubblewrap and AppImage (`AppImageContain`): it needs bwrap 0.5 or newer for `--clearenv` and `--perms`; check `bwrap --help` if an option ever gets renamed. The AppImage runtime still puts the squashfs image right after the ELF section headers, and the script finds it the same way the runtime does. If a new runtime changes that, or more AppImages switch to DwarFS, unpacking falls back to the sandboxed `--appimage-extract` and says so. `unsquashfs -o` (offset) has been there since squashfs-tools 4.4. Socket names it looks for: `$WAYLAND_DISPLAY`, `/tmp/.X11-unix`, `$XDG_RUNTIME_DIR/pipewire-0` and `$XDG_RUNTIME_DIR/pulse/native`.
- xdg-dbus-proxy (`AppImageContain` with `dbus=on`): it relies on `--filter`, `--talk=NAME` and `--fd=FD` (the proxy writes one byte when ready and exits when that pipe closes), and on bwrap's `--sync-fd`. The services it lets through are `DBUS_TALK` at the top of the script: `org.freedesktop.ScreenSaver` and `org.freedesktop.Notifications`.
- Chromium (`tmphost -b`): it relies on `--host-resolver-rules`, and on `--user-data-dir` giving a window of its own. A browser that drops an option ignores it without a word, so the `tmphost -b` check below is the only way to notice. New browser command names go in `BROWSERS` at the top of the script. If Firefox ever gets a launch option for mapping a host, it can join.
- GnuPG (`pw_manager`, `file_encrypt`, `folder_encrypt`): the `--s2k-*` options and `--pinentry-mode loopback`. If gpg ever changes its defaults, existing vaults still open, since gpg reads the parameters from the file itself.
- GitHub Actions (`.github/workflows/checks.yml`): the runner's Ubuntu blocks bwrap's user namespaces through AppArmor, and the workflow lifts that with `sysctl kernel.apparmor_restrict_unprivileged_userns=0`. It uses `actions/checkout@v5`; bump the major version when GitHub deprecates it.
- kitty themes: the prompt palettes in `zshrc` and `bashrc` are copied from [NullAngst/kitty-themes](https://github.com/NullAngst/kitty-themes). If a theme there changes color or a new one shows up, update the `_prompt_palette` lines in both files (accent = cursor, white = foreground, black = background, red/green/blue = color1/color2/color4, gray = color8), the theme list in `use_my_zsh.sh`, and the README.
- The raw GitHub URL in `use_my_zsh.sh` (`ZSHRC_URL`) and the clone URL in `funcupdate.sh` (`REPO_URL`) assume the repo stays at NullAngst/shell_functions with `main` as the default branch. If it moves, both stop working.
- Code that moves files from old names. `pw_manager`, `media_transcode`, `ripcd` and `funcupdate` each move files from their old hyphenated names on first run. Once you're sure every machine has run the new versions (give it a few months), the `OLD_*` variables and the `migrate_dir` / `init_config_dir` / old-lib-dir cleanup code can go. Leave them in until then, since removing them strands anyone who updates late.
- The flags and profile keys from before `media_transcode` 12, which both scripts still take. Before dropping those, grep your crontabs, systemd units and `~/.config/media_transcode/*.conf` on every machine for the old names (`SCAN_DIR`, `MIN_SIZE_GB`, `MAX_OUTPUT_PCT`, `SCRATCH_DIR`, `WIP_DIR`, `HW_DECODE`, `HDR_MODE`, `AUDIO`, `--max-ratio`, `--wip` and so on, the README has the full table). When nothing turns up, delete `OLD_FLAGS`, `OLD_SHORT`, the old-key cases in `set_setting`, `fold_legacy_audio` and the `audio`/`audio-codec`/`set` cases in `parse_args`.

## Every couple of months

You need a clone of the repo (`git clone https://github.com/NullAngst/shell_functions.git`), `shellcheck` and `zsh`, plus `ffmpeg`, `gpg` and `zstd` or `7z` for the tests. I use apt, so in my case `sudo apt install shellcheck`. It depends on your system. Skip the tests for whatever you don't have.

Steps 1 to 18 change nothing outside a temp folder. Run the scripts with `bash`, since files uploaded through the GitHub web UI lose their executable bit.

Lint:

1. Step into the clone and pull: `cd shell_functions && git pull`
2. Run shellcheck on every script and the tests: `shellcheck ./*.sh tests/*.sh`. It should print nothing at all, notes included.
3. Run it on the bash config too: `shellcheck -s bash bashrc`. It should print nothing.
4. Syntax-check the zsh config: `zsh -n zshrc`. It should print nothing.

Tests. CI runs 2 to 10.5 on every push to main and every pull request, so a green check on GitHub covers them for the runner's tool versions, but not for yours:

5. media_transcode: `bash tests/media_transcode_test.sh`. It makes its own clips and its own throwaway home, takes a minute or two, and should end with `0 failed`. Without ffmpeg and libx265 it skips itself. It runs the podman variant through a stand-in podman, so it can't check the image, the GPU or the newer ffmpeg in it. Steps 15 to 17 cover those by hand.
6. The smaller commands: `bash tests/small_tools_test.sh`. It should end with `0 failed`. It runs cleandir, vcp, vmv, scrmgr, the shred scripts, moveav, sort_by_type, decode, ffile, the encrypt scripts, unpack, 2flac and `funcupdate -u` on files in a temp folder, and skips parts whose tools you don't have.
7. What can't be run start to finish: `bash tests/functions_test.sh`. It should end with `0 failed`. It covers functions out of pw_manager, ripcd, use_my_zsh and system_update, and the prompts from both rc files.
8. The sudo handling: `bash tests/sudo_reexec_test.sh && bash tests/sudo_wrapper_test.sh`. No check should fail.
9. tmphost: `bash tests/tmphost_test.sh`. It should end with `0 failed`. It works on a copy of the script pointed at a hosts file in a temp folder, so your real one isn't touched. It needs `script` (util-linux) for the part that waits for Enter and skips that without it.
10. AppImageContain: `bash tests/appimage_contain_test.sh`. It should end with `0 failed`. It makes its own throwaway home, so your real containers aren't touched. It needs `bwrap`, `mksquashfs` and `unsquashfs` for the sandbox half and `dbus-daemon`, `dbus-send` and `xdg-dbus-proxy` for the D-Bus part; without them it says `skip` for those parts.

10.5. pack and unpack: `bash tests/pack_test.sh`. It should end with `0 failed`. It packs and unpacks real files in a temp folder, in every mode, goes through every item of the settings screen, and stops, breaks and changes things along the way. It needs `zpaq`, `xz`, `bzip3`, `gpg` and `script`, and skips the parts whose tools you don't have.

In CI, `PK_REQUIRE=1`, `MT_REQUIRE=1`, `ST_REQUIRE=1`, `TH_REQUIRE=1` and `AIC_REQUIRE_SANDBOX=1` turn those skips into failures.

By hand, for what the tests can't see:

11. Check the help of every script: `for f in *.sh; do bash "$f" -h >/dev/null 2>&1 || printf '%s\n' "$f"; done`. It should only list scripts whose required tool you don't have installed (screen, ufw, rsync), plus `audio_convert_functions.sh`, which only answers to 2mp3, 2flac or 2ogg.
12. Run `bash funchelp.sh`. It should list every `.sh` file in the repo.
13. Make a temp dir with a zip inside a folder inside a tar.gz and run `bash unpack.sh -n` on it, then without `-n`. The zip should come out too.
14. Make a temp dir with two subfolders that each hold an `ep1.mkv`, plus a file with no extension and a `.tar.gz`. Run `bash sort_by_type.sh -n` on it, then `bash sort_by_type.sh -r`. You should get `Video/mkv/ep1.mkv` and `Video/mkv/ep1_1.mkv`, the extensionless file in `Text/no_ext` (or `Other/no_ext` without `file`), the tarball in `Archives/tar.gz`, and the subfolders gone. A second run should report `moved 0 file(s)`.
15. HDR: make a PQ clip in an empty folder with `ffmpeg -f lavfi -i testsrc2=s=1920x1080:d=3 -vf format=yuv420p10le -c:v libx265 -x265-params colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc hdr.mkv`.
15.5. Run `bash media_transcode.sh -i . --larger-than 0 --max-height 0 --give-up-at 0 -y` on that folder, once plain and once with `--tonemap-backend zscale`, deleting `hdr_shrunk.mkv` in between. The header should name the backend, the file should show an `HDR :` line, and `ffprobe -v error -show_streams hdr_shrunk.mkv | grep color_` should say bt709 for transfer, primaries and space. On a machine without a working GPU, libplacebo fails its start-up test and the run says so and falls back to zscale; that's expected.
16. The podman variant, on a machine with podman and an AMD or Intel GPU: run step 5 of the setup in `media_transcode_podman_README.md`. It should print `VAAPI_OK`.
16.5. Run `bash media_transcode_podman.sh -i . --larger-than 0 --encoder vaapi --give-up-at 0 -y` on a folder with a short clip in it. The header should say `ffmpeg : from podman image ...`.
17. The settings screen: `HOME=$(mktemp -d) bash media_transcode.sh` in a terminal, with a scratch home so your real profiles aren't touched. The bottom line should read `Profiles: l load   e edit   s save   r remove`. Type `2`, then `700mb`, and item 2 should say `700 MiB`.
18. tmphost's browser mode, on a desktop: `bash tmphost.sh -b example.com 127.0.0.1`. A window should open and fail to connect.
19. AppImageContain, with a real game container. Picture and sound should come up, and a controller should work with `profile=gaming`. With `dbus=on`, the screen shouldn't dim during a long stretch of controller-only play. `-m` should put it in the applications menu with its icon, and it should launch from there.
20. pw_manager's screens, which the tests don't cover: make a throwaway vault in a temp directory, add an entry, save, reopen it, export to CSV and import that CSV into a second vault. The entry should be there each time. That covers every gpg and tar path in it.
20.5. Run `bash pack.sh` with nothing after it, type 1 and pick a folder of a few GB, set 9 to keep the original, press Enter, and compare the time with the estimate. Move the original aside, run `bash unpack.sh` on the archive, then `diff -r` the two. It should print nothing. If the estimate is far off, change the factors in `estimate` in `pack.sh`.
21. Run `sudo bash system_update.sh` on one machine, since package manager flags drift. It should finish without an error.
22. Clear out old ffmpeg images: `podman image prune -f`. Each `media_transcode_podman` run pulls the image, and old layers pile up.
23. Change the "Last checked" date at the top.

## If something is wrong

- shellcheck reports something new: a new release sometimes adds checks. Fix what it finds rather than adding a disable comment, unless the code is right and shellcheck can't tell (trap handlers, jq filters in single quotes). Every existing disable has a comment saying why. Trap handlers carry both `SC2317` and `SC2329`, since shellcheck 0.9 and 0.10+ report the same thing under different codes.
- A red check on a pull request: this usually means step 2. Run the same line on your machine.
- The sandbox tests fail in CI with a uid map error: a newer runner image renamed the `sysctl` setting. Look up the new name and change it in `.github/workflows/checks.yml`.
- `funchelp` is missing a command: add it there and in the README.
- Every HDR file fails to verify in `media_transcode`: a new ffmpeg leaves HDR metadata on converted files. The originals are kept, so nothing is lost. Start with the HDR names under "What can go stale".
- Games lose sound or picture after a desktop update: check the socket names `AppImageContain` looks for first.
- DNS doesn't work inside a container while the network does: `/etc/resolv.conf` stopped being a symlink or points somewhere new. Fix how `AppImageContain` mounts it.
- Games started dimming the screen again with `dbus=on`: KDE or GNOME moved screen-awake requests to another name. Add it to `DBUS_TALK`.
- `tmphost -b` shows the real site: the browser dropped an option. Look for what replaced `--host-resolver-rules`.
- ripcd stops finding covers: check what format the archive serves now, and that `is_picture` accepts it.

## When you change something

1. Make the change on a branch.
2. If you touched `media_transcode.sh` or `media_transcode_podman.sh`, make the same change in the other. They're the same script apart from where ffmpeg comes from. `diff media_transcode.sh media_transcode_podman.sh` should only show: the header comment, `FFMPEG_CONTAINER`, the config and log folder names, `adopt_base_profiles` in place of the config/log `migrate_dir` calls, the help intro and `--ffmpeg-container` text, `container_mounts`, `build_ff_cmds`, `prepare_container`, `detect_ffmpeg`, the container checks in `validate_settings`, the menu's title, Advanced line and image prompt, and the header's `ffmpeg :` line. Anything else showing up there is drift; copy the change across.
3. Run the greps under "House rules" below. They should print nothing.
4. Run steps 2 to 12 of the checks above, plus the ones for the script you changed.
5. Bump the version where a script has one (`VERSION` in `media_transcode.sh` and `media_transcode_podman.sh`, which move together, `SCRIPT_REVISION` in `ripcd.sh`). A release bumps the minor number, no patch numbers.
6. If you added or renamed a script, update `funchelp.sh` and the README.
7. Add an entry at the top of `CHANGELOG.md` in the [Better Changelogs](https://github.com/NullAngst/Better_Changelogs) format.
8. Push, then `funcupdate` (or `funcupdate -u`) on the machines that use it.

Now the scripts are linted, tested, and current with upstream, and everything is working as it should be.

### House rules

Anything these find is a regression.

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
