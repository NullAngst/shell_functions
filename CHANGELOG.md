# Changelog

Format: [Better Changelogs](https://github.com/NullAngst/Better_Changelogs)

## 2026.12.23 - New command, tmphost

* Added `tmphost <domain> <ip>`: points a domain and its `www` name at an IP through `/etc/hosts`, and takes the entry back out when you press Enter or Ctrl+C, or close the terminal. It takes either name, or a pasted URL. `-k` leaves the entry in, and `-c` removes everything it has added.
* Added `tmphost -b <domain> <ip>`: opens a throwaway browser window where only those two names go to that IP. No root, and the hosts file isn't touched. Needs a Chromium-based browser.
* Added `tests/tmphost_test.sh`, which CI runs, and a tmphost check in `tests/sudo_reexec_test.sh`.

Why: Looking at a site on a new server before its DNS moves meant editing the hosts file by hand, and remembering to undo it afterward.

## 2026.12.23 - Security patches, bug fixes, faster unpack and pw_manager

* BREAKING: `scrmgr resume` and `scrmgr kill` take the whole session name. screen matches the start of a name, so with no session called `web`, `scrmgr kill web` killed `webserver`. If two sessions share a name, use the `PID.NAME` from `scrmgr list`.
* BREAKING: ripcd names a few albums differently. Dots at the front of an artist's folder go, since they hid it, a name made only of characters a file can't have becomes `_`, and long names get cut (artist and album to 100 bytes, tracks to 200). A half-finished rip of one of those starts over instead of resuming.
* SECURITY: ffile and pw_manager ran Python files from the current folder. Running `ffile suspicious_file` in a folder that also held a `collections.py` ran that file. In pw_manager it was `csv.py`, during CSV import or export, with the open vault in reach.
* SECURITY: unpack could write outside the folder it was working in. An archive holding a symlink `x` that leads nowhere and a file `x.gz` got the contents of `x.gz` written to wherever `x` pointed.
* SECURITY: use_my_zsh writes the zshrc as the account it's for, not as root. The owner of the home folder could swap `.zshrc` for a symlink at the right moment and have root overwrite, or hand over, the file it pointed at.
* SECURITY: AppImageContain mounts the app's `.appimage_contain` folder read-only inside the sandbox. The checks from 2026.12.17 look for swapped symlinks before a run, but a copy that was already running could still swap one in after the check.
* SECURITY: AppImageContain runs `unsquashfs` in a sandbox too. Versions before 4.5.1 can be made to write outside the folder they unpack into (CVE-2021-40153, CVE-2021-41072).
* SECURITY: file_encrypt makes decrypted files readable only by you. They got your default permissions before, which on most systems let other users read them too.
* SECURITY: pw_manager opens vim with its viminfo, swap, undo and backup files off. Deleting or changing a password line in vim saved it to `~/.viminfo` in plain text.
* SECURITY: decode, ffile and pw_manager filter U+009B and the other C1 control characters on a terminal. Some terminals act on them like an escape sequence.
* SECURITY: ripcd downloads cover art over https. The Cover Art Archive lists its images with http links.
* SECURITY: zshrc doubles a `%` in a branch name. The prompt read `%F{red}` in one as a color, and zsh before 5.8.1 could run a command hidden that way (CVE-2021-45444).
* Fixed vmv deleting a file that was moved to where it already was, like `vmv file .` in the file's own folder. rsync before 3.2.6 removes the source, which was the only copy. vmv now refuses.
* Fixed shredfolder accepting `///`, `../..`, `link//` and your home folder. It checks the real path now, and refuses `/`, your home, any folder holding it, and any folder you're in.
* Fixed folder_encrypt extracting over an existing folder with an accented name in the C locale, which overwrote the files in it. It unpacks into a temp folder first now, so a failed decrypt leaves nothing behind either.
* Fixed an exported `CDPATH` sending moveav, sort_by_type and others to a different folder with the same name.
* Fixed `cleandir -r` breaking git repos. It removed empty folders inside `.git`, and git needs some of them.
* Fixed pw_manager saving over a symlink. Opening a vault through one and saving left the real vault without the change and put a separate copy in place of the link.
* Fixed pw_manager treating a vault as free when another user's process had it open.
* Fixed pw_manager dropping spaces at the start and end of entry and CSV passwords, showing an old search in a freshly imported vault, and keeping the password in the clipboard when the terminal was closed within 45 seconds.
* Fixed funcupdate removing the old scripts before the new ones were copied. A full disk left you with no commands, funcupdate included. It also sets permissions other users can read, whatever root's umask is.
* Fixed Ctrl+C in 2mp3, 2flac and 2ogg. It only stopped the current file and went on with the next. Killing one left a half-written file, which the next run skipped as finished.
* Fixed ripcd failing every FLAC track when the cover art download returned an error page.
* Fixed ripcd stopping when you typed `08` or `09` for a disc, track or release, and `sort_by_type -d 08` doing the same.
* Fixed AppImageContain refusing to start a container after `env+=NAME=` with nothing after the `=`, and dropping the `=` from an argument like `--mode=`.
* Fixed media_transcode and media_transcode_podman using the same temp file for `Season 1/01.mkv` in two libraries, when two runs shared a temp dir. Both are version 14.
* Fixed vcp, vmv and unpack failing on names with a colon, like `Live: 1999.flac`. rsync and tar took the first part for another computer.
* Fixed system_update skipping users' Flatpaks after the first user, if anything it ran read from standard input.
* Fixed use_my_zsh joining two lines in `/etc/shells` when the last one had no line break.
* Fixed moveav and sort_by_type treating TypeScript files as video. They look inside `.ts` and `.mts` files now, if `file` is installed.
* Fixed file_encrypt saying a file was deleted when you gave it a symlink. The real file was still there.
* Fixed decode mangling text with a lone `%`, and showing nothing for hex or binary spread over lines.
* Fixed cleandir doing nothing when given a symlink to a folder.
* Fixed the bash prompt not showing the branch in a new repo with no commits.
* Changed unpack to stop starting a process for every file it looks at. In testing, an archive with 20,000 files in it went from 11 seconds to 0.8.
* Changed pw_manager to read each entry once. In testing with 400 entries, every key press took 1.5 to 2.5 seconds, and now takes about a hundredth of one.
* Changed shredfile and shredfolder to warn when a file has other names (hard links), since those lose their contents too.
* Added `tests/small_tools_test.sh` and `tests/functions_test.sh`, 110 checks for the fixes above. 56 of them fail on the old scripts. CI runs both, and checks the rc files.
* Changed `changes.md` to `CHANGELOG.md`, in the Better Changelogs format. Every old entry is still here.

Why: A second line-by-line review of the whole repo. Several of these lost files or ran code from the folder you were in, and none of the smaller scripts had any tests. Nearly all were reproduced before being fixed. The exceptions come from reading the code: the two timing attacks (use_my_zsh and AppImageContain), and the holes in older versions of zsh and unsquashfs.

## 2026.12.20 - Bug fixes

* bashrc, zshrc: `sudo system_update` (or `sudo funcupdate`, `sudo ufw_tui`, `sudo use_my_zsh`, or any of these scripts) works on distros whose sudo `secure_path` leaves out `/usr/local/bin` and `~/.local/bin`. A small `sudo` function hands sudo the full path when the command is a symlink into a shell_functions folder. Anything else, a path, or a command after an option like `-u` goes to sudo untouched
* That also covers a machine still running copies from before the scripts asked sudo themselves, which say "this must be run as root" and can't be reached through sudo
* funcupdate: after a system-wide update, warns when the user who ran sudo still has a per-user install in `~/.local/bin`. The rc files put that folder first on PATH, so those links keep running the old copy and the update never shows up. The warning names the commands and gives the command that removes them
* README: covers the stale per-user install, the "this must be run as root" message from old copies, and copying the new rc file over your own
* `tests/sudo_wrapper_test.sh`: checks the wrapper in interactive bash and zsh with a fake install and a fake sudo. Four of its cases fail on the old rc files. CI runs it

Why: `sudo system_update` still failed with "command not found" on a machine with an older install. The scripts' own fix only helps once they're updated, and typing sudo first is habit, so the shell now handles it.

## 2026.12.17 - Security patches

* AppImageContain: a sandboxed app could read any file you can read, from its second run on. Its home is the container folder, so it can write to `.appimage_contain/` inside it, and bwrap follows symlinks in the paths it binds. An app that swapped `machine-id` for a symlink to, say, `~/.ssh/id_ed25519` got that key as `/etc/machine-id` on the next run. Swapping the `app` folder or `.appimage_contain` itself for a symlink worked the same way
* AppImageContain: before binding, a `.appimage_contain` or `app` that is a symlink now stops the run with a message, and a `machine-id` that isn't a plain file is replaced with a new one. Writing a new `machine-id` removes whatever is there first, so a dangling symlink can't redirect the write outside the folder
* AppImageContain: `-u` refuses to swap through a symlinked `.appimage_contain`, where its moves and deletes would have landed somewhere else
* AppImageContain: a share that no longer leads where it was saved (a symlink put in its way, which the app can do to a share inside its own folder) is skipped with a warning. `share-=PATH` also matches the path as saved, so such a share can be removed
* tests/appimage_contain_test.sh: checks for each of the above, run in real sandboxes. Nine of them fail on the old script
* vmv: a source folder whose name starts with `-` was moved, but its emptied folders stayed behind, since find read the name as an option
* ripcd: "Start over" lost `-v`, and failed when the file had no executable bit. It now runs the script through bash with the original flags
* pw_manager: on exit it turned flow control on, even for a shell that had it off for its own Ctrl+S. It now puts the terminal back the way it was

Why: A full review of the repo. The AppImageContain hole defeats the point of the sandbox, and it was confirmed by having a test app read a file outside its folder. The rest were reproduced before fixing.

## 2026.12.17 - Bug fixes

* funcupdate, system_update, ufw_tui, use_my_zsh: started as a regular user, they now re-run themselves through sudo by full path and pass their arguments along. Before, funcupdate said "Run it with sudo", and `sudo funcupdate` then failed with `command not found` on distros whose sudo `secure_path` leaves out `/usr/local/bin`, like RHEL and its clones. The only way through was `sudo su`
* If sudo isn't installed, each one says so and stops, as before
* use_my_zsh: going through sudo sets `SUDO_USER`, so it still finds "you" the same way
* Usage lines, funchelp and the README say to run them without `sudo`. The README covers running an older funcupdate once by full path: `sudo /usr/local/bin/funcupdate`
* `tests/sudo_reexec_test.sh`: checks all four hand sudo the right command with a fake id and a fake sudo, and that `funcupdate -u` never asks for root. CI runs it

Why: On those systems the error message pointed at a command that could not work, so updating needed a root shell.

## 2026.12.13 - New features

* media_transcode, media_transcode_podman 13: profiles can be listed, shown, edited and deleted from the script
* `--list-profiles` prints each profile and the folder it scans
* `--show-profile NAME` prints every setting in a profile as a flag, with `*` where it differs from the default
* `--edit-profile NAME --quality 22 ...` changes those settings in the profile, prints what changed, and saves. `-n` shows the changes without saving
* `--edit-profile NAME` on its own opens the settings screen on that profile. Enter saves back to it without starting a run, and `q` asks before throwing away changes. Settings that would stop a run are listed, and saving anyway is allowed
* `--remove-profile NAME` removes a profile, asking first unless `--yes` is given
* The settings screen gets a profiles line: `l` load, `e` edit, `s` save, `r` remove. `l` and `e` list the profiles numbered and take a number or a name. Loading starts from the defaults, so the screen then shows exactly that profile. `e` edits in place: Enter saves and returns to the screen, `q` returns without saving
* media_transcode_podman_README.md: how to see, change, rename and remove profiles, from the command line and from the settings screen
* `--audio-languages` and `--subtitle-languages` (settings screen item 10, "Languages"): keep only tracks in the listed languages. Default `eng` for both. Untagged and `und` tracks are always kept. If no audio track is in a listed language, all audio is kept. `en`, `eng` and `english` all match, as do the bibliographic and terminology codes (`ger`/`deu`). The plan line says what was left out, like `Audio : 2 copied, 9 left out (fre,ger,ita)`. Items 10 to 16 move to 11 to 17
* Early give-up: at 10% and 25% of the way through, the final size is projected from progress. If it reaches `--give-up-at`, the encode stops, the original is kept, and the file goes on the no-gain list. Before, a file only stopped when it actually reached the limit, which for a file on track for 40 GiB from 15 GiB meant about a third of the encode
* `kill <pid>` now stops a run within seconds, like Ctrl+C. Encodes run in the background with the progress meter on a FIFO, so signals reach the script's handlers at once instead of after the whole file (99 seconds against 6 in testing). The header shows the command next to "Stop now"
* `tests/media_transcode_test.sh`: 48 checks with real encodes on generated clips, for both scripts (the podman one through a stand-in podman that refuses unmounted paths): languages, early give-up, HDR tags, kill, profile commands, old flags, dry runs. CI installs ffmpeg and runs it

Why: Changing one setting in a profile meant reloading it, saving it again under the same name with a dry run, or editing the .conf file by hand, and none of it showed what had changed. Blu-ray rips carried up to 11 audio and 17 subtitle tracks, most of them not wanted. A 4K AV1 file ran for about half an hour before the size check stopped it. A plain kill waited for the current movie to finish. And until now nothing tested media_transcode beyond shellcheck.

## 2026.12.12 - Bug fixes

* media_transcode, media_transcode_podman: GPU decode works again with ffmpeg 7.1 and newer. Those versions treat `-colorspace` and `-color_range` as something the filter chain must deliver. With frames still on the GPU after scale_vaapi or scale_cuda, ffmpeg inserted a converter that can't run there ("Impossible to convert between the formats supported by the filter 'Parsed_scale_vaapi_0' and the filter 'auto_scale_0'"), so every file fell back to CPU decode. The filter chain now ends with `setparams` carrying the same values, which declares them without converting
* media_transcode, media_transcode_podman: when libplacebo fails its start-up test both ways, the warning gives both reasons (on its own, and with ffmpeg's Vulkan device)
* media_transcode_podman_README.md: no longer claims the Vulkan device path makes libplacebo work in the linuxserver image. Its libplacebo (7.360.1) is older than API 365, which the image's ffmpeg needs before it can share its device, so HDR goes through zscale until the image updates libplacebo. Troubleshooting covers that and the GPU decode error

Why: The first run on real hardware showed every file falling back to CPU decode, and libplacebo failing in the image for a second reason the first fix didn't cover.

## 2026.12.12 - Backend overhaul

* New script `media_transcode_podman`: media_transcode with ffmpeg and ffprobe run from a podman image (`lscr.io/linuxserver/ffmpeg:latest` by default). For distros whose ffmpeg or Mesa leave out HEVC, like openSUSE, so AMD and Intel GPU encoding works without third-party repos or compiling
* Each call in it is a throwaway `podman run --rm` with no network, `/dev/dri` passed in with the user's groups, and only the input, output, archive, temp and in-progress folders mounted at the same paths. The image's entrypoint is skipped, since it prints to stdout and switches users by file owner
* It pulls the image at the start of each run, and falls back to the copy on disk if the pull fails. `--nice` is applied inside the container
* It keeps its profiles in `~/.config/media_transcode_podman/` and copies media_transcode's profiles there on first run. It shares the library lock folder with media_transcode, so both can run on one library
* `media_transcode_podman_README.md`: setup, every option explained, and how to make, copy, combine and schedule profiles, with examples
* Both scripts: libplacebo builds that can't load Vulkan by themselves (the linuxserver image's is one) now get a Vulkan device from ffmpeg. With vaapi, the Vulkan device is derived from the VAAPI one, so frames go back to the encoder without a copy through the CPU. A start-up test checks the whole chain and falls back to zscale if any part fails
* Both scripts: `--tonemap-curve auto` on libplacebo now means bt.2390. libplacebo's own default put HDR reference white at about 66% of SDR white in testing, bt.2390 at about 85%
* Both scripts: when GPU decode fails and the CPU retry works, the run prints ffmpeg's reason, writes it to the run log, and keeps the ffmpeg log as `..._gpu_decode_failed.log`. Before, the reason was thrown away

Why: On openSUSE, AMD GPU encoding needed an ffmpeg and Mesa from somewhere else, and a podman image is the one source that needs no third-party repo, compiling or distrobox. Keeping it as its own script leaves media_transcode free of podman. A test run in the container showed libplacebo failing to load Vulkan, which would have sent every UHD HDR file through slow CPU tone mapping, and GPU decode failing with no way to see why.

## 2026.12.11 - AppImageContain features, tests and CI

* AppImageContain: shared folders and files with `share+=PATH[:rw]` (read-only unless `:rw`), `share-=PATH` and `share=`, or `-S` when making a container. They show up at the same path as outside, and a missing one is skipped with a warning
* AppImageContain: per-container environment variables (`env+=KEY=VALUE`) and app arguments (`arg+=ARG`), applied on every launch and from menu entries
* AppImageContain: `dbus=on` (or `-b`) gives a filtered session bus through xdg-dbus-proxy that only reaches org.freedesktop.ScreenSaver and org.freedesktop.Notifications, so games can keep the screen awake. The proxy stops when the app does
* AppImageContain: the edit menu has list editors for shares, environment and arguments, and adding a container from the menu asks about D-Bus and one shared folder
* AppImageContain: fixed `/` passing the folder-safety check. bash doesn't match `"${1%/}"/*` when the expansion is empty, so `/` was treated as a safe folder
* tests/appimage_contain_test.sh: unit tests for the ELF reading, names, settings, the folder-safety check and the settings file, plus real sandbox runs of a fake AppImage that check what it can and can't see
* GitHub Actions: a Checks workflow runs shellcheck on every script and runs the tests on pushes to main and pull requests. It builds and releases nothing

Why: Using it on real games showed a disc image had to be copied into every container, Wayland and Electron settings had to be typed on every launch, and the screen could lock during controller-only play. The repo had no automated checks, and the first test run found the `/` bug.

## 2026.12.11 - New command, AppImageContain

* AppImageContain: runs AppImages in a bubblewrap sandbox that sees one folder of yours, which becomes the app's home
* Unpacks with unsquashfs at the offset the AppImage runtime uses, so nothing from the AppImage runs on the host. Without unsquashfs, or for non-squashfs AppImages, the AppImage's own extractor runs in a sandbox with no network
* Two profiles: app (screen, sound, GPU) and gaming (adds controllers through /dev/input, hidraw and udev)
* Network, X11, profile and a menu entry are set per container, from the menu or with `-e NAME key=value`. Network off leaves only loopback
* No arguments opens a menu to run, add, edit or remove containers
* `-u` swaps in a new AppImage and keeps everything else. `-d` takes a container off the list and out of the applications menu, then asks before deleting its folder
* Each container gets its own machine-id, a cleared environment and no D-Bus
* funchelp, README and maintenance.md list the new command

Why: An AppImage runs as you with your whole home folder open to it. Games from small projects get run without anyone auditing them, so now they get a folder of their own and nothing else.

## 2026.12.10 - media_transcode UX overhaul

* media_transcode 12: options renamed so each says what it does. `--input-dir`, `--larger-than`, `--max-height`, `--bit-depth`, `--give-up-at`, `--output-dir`, `--output-suffix`, `--originals keep|archive|delete`, `--archive-dir`, `--temp-dir`, `--in-progress-dir`, `--gpu-decode`. The README has the full old-to-new table
* Every flag is now its profile key with dashes (`--max-height` is `MAX_HEIGHT`), and every key has a flag. `--x265-preset`, `--x265-params`, `--nvenc-preset` and `--extensions` are new flags; before, those needed `--set`
* `--audio` plus `--audio-codec` became one option, `--lossless-audio keep|eac3|aac|opus`
* `--profile` takes a name or a path to a .conf file, replacing `--config`
* Old flags and old profile keys still work. Old flags print the new name, a profile with old keys says so when it loads, and saving it again writes the new keys
* `--help` starts with examples and is grouped by question: which files, how to encode, HDR, where files go
* Settings screen grouped the same way, with labels matching the flags. Validation errors name the menu label and the flag, so they read the same from the menu and from cron
* Originals are now kept by default. The old default moved them to an archive dir that had no default, so a first run without a profile couldn't start
* `--skip-codecs` takes h265, x265, x264 and avc as well as ffprobe's names. `--extensions` takes commas and leading dots
* Bug fix: Ctrl+C or an error while an original was being copied to the in-progress dir (WIP dir) on another filesystem left a partial copy there, and every later run skipped that file as "already in the WIP dir". Partial copies from any move are now removed, as long as the source still exists
* Bug fix: archived files that clash with an existing name got their timestamp put in the wrong place when a folder name had a dot and the file had no extension
* The Ctrl+C and error cleanup now share one function, so they can't drift apart
* HDR on the zscale backend: `--tonemap-curve auto` now means mobius instead of hable. Measured on a 1000-nit master, hable put HDR reference white (203 nits) at 76% of SDR white and 100 nits at 62%, which is why converted files looked dim. Mobius puts them at 92% and 84%. `--tonemap-curve hable` still gets the old look, with more highlight detail. libplacebo's `auto` is unchanged

Why: The old option names were too much alike to use without the help open (`--min-size` vs `--max-ratio`, `--scratch` vs `--wip`, `--archive` vs `ORIGINALS=move`), and flag names didn't match profile keys. The partial-copy bug could strand a file in the in-progress dir until someone deleted it by hand. Tone mapped files on zscale came out noticeably darker than the source looked.

## 2026.12.01 - New command, sort_by_type

* sort_by_type: pulls files out of the subfolders of a directory into Category/extension folders (Audio, Video, Images, Text, Documents, Archives, Other), like Video/mkv or Audio/flac
* Depth flag `-d` (default 1, 0 for unlimited), plus `-l` loose files, `-a` hidden files, `-c` copy, `-n` dry run, `-r` remove emptied folders, `-q` quiet
* Unknown or missing extensions fall back to `file --mime-type`, and go to Other when `file` isn't installed
* Never overwrites: name clashes get `_1`, `_2`, ... suffixes, and the dry run shows the same names a real run would use
* Files already inside the category folders are skipped, so a rerun only sorts new files
* funchelp, README and maintenance.md list the new command

Why: Moveav only sorts one folder in place. Flattening a folder full of folders and splitting it by type and extension had to be done by hand.

## 2026.11.25 - media_transcode HDR support

* media_transcode 11: HDR10, HLG, HDR10+ and Dolby Vision files are tone mapped to SDR BT.709 instead of skipped. BT.2020 SDR files are gamut mapped to BT.709
* Two backends: libplacebo (GPU through Vulkan, reads HDR10+ and the Dolby Vision RPU) and zscale + tonemap (CPU). `auto` tests libplacebo at start and falls back to zscale with the reason printed
* Dolby Vision without an HDR10/HLG base layer (profile 5) is only converted with libplacebo, always with CPU decode, and skipped and logged otherwise
* BT.2020 files with no transfer tag are still skipped and logged, since they could be HDR or SDR
* New settings `HDR_MODE` (tonemap/skip), `TONEMAP_BACKEND` (auto/libplacebo/zscale), `TONEMAP_CURVE` (auto/hable/mobius/reinhard/bt.2390/spline), as flags `--hdr`, `--tonemap-backend`, `--tonemap-curve` and menu item 15. Advanced moved to 16
* Converted files are encoded through `-filter_complex`, have HDR and Dolby Vision frame metadata stripped, and get `-dolbyvision 0` on encoders that know it. ffmpeg 6.1 otherwise copies the source's mastering display and light level metadata onto the SDR output
* The verify step now fails a converted file whose output isn't tagged bt709 or still carries HDR / Dolby Vision metadata, so the original is kept
* With GPU encoders, HDR files decode on the GPU and download to system memory for tone mapping, then retry with CPU decode on failure as before
* Skip messages and the HDR log say why a file was skipped. The summary counts how many outputs were converted to SDR, and the marker tag records the backend
* fmt_size printed negative byte counts raw, e.g. "saved -841278 B" when outputs grew

Why: HDR sources had to be converted by hand. Tone mapping in the script makes them part of the normal batch, and the metadata stripping plus the verify check keep an SDR file from going out tagged as HDR.

## 2026.11.25 - Backend overhaul, Security patches

* Every script now parses its flags with getopts (long options like `--help` go through getopts too) and takes `-h` / `--help`
* Plain tests use `[ ]` instead of `[[ ]]` and `(( ))`. `[[ ]]` is left only where it does pattern matching, `(( ))` only for `for` loops
* Root checks use `id -u` instead of bash's `$EUID`
* `LC_ALL=C` on every command whose output gets parsed (df, ffmpeg -encoders/-filters, cdparanoia, pacman, getent)
* Trap handlers carry both shellcheck codes (SC2317 and SC2329), so the scripts pass clean on shellcheck 0.9 through 0.11
* Install directory renamed from `lib/shell-functions` to `lib/shell_functions`, matching the repo. funcupdate removes the old directory and its symlinks
* funcupdate: new `-u` / `--user` mode deploys to `~/.local` for Option A installs, which had no updater before
* funcupdate: no longer replaces a file in the bin directory that it didn't create, it skips that command with a warning
* system_update and funcupdate: log file renamed to `/var/log/system_update.log`
* system_update: package cleanup (autoremove, depclean, orphan removal) only runs when the upgrade before it succeeded. A depclean after a half-finished Gentoo world update can remove things the system still needs
* system_update: `emerge --ask=n`, so an `--ask` in EMERGE_DEFAULT_OPTS can't stall an unattended run
* system_update: openSUSE MicroOS, Aeon and Kalpa (read-only root) now update through `transactional-update dup`
* system_update: added Solus (eopkg), unused Flatpak runtimes get removed, NixOS uses `nixos-rebuild switch --upgrade`
* pw_manager: bug fix. Closing a vault, or typing a wrong password, quit the whole program instead of going back to the menu
* pw_manager: settings and the known-vaults list moved to `~/.config/pw_manager/`, old files are moved over on first run
* pw_manager: new vaults (made directly or by CSV import) are locked while being created and added to the known-vaults list
* pw_manager: vault paths are stored absolute, so the list works from any directory
* pw_manager: arrow keys work in terminals that send application cursor codes (ESC O A)
* pw_manager: editor picked from `$VISUAL`, then `$EDITOR` (arguments allowed, like `code -w`), then nano, then vi
* pw_manager: a vault in a folder you can't write to now says so, instead of claiming it's open elsewhere
* pw_manager: settings that can't be saved show a message instead of crashing the program
* ripcd 6.1: composers were never found. The lookup read a composer relation off the recording, but MusicBrainz keeps it on the work. Now follows recording to work to composer or writer
* ripcd: hidden track detection never fired, since cdparanoia doesn't list a track 0. It now checks whether track 1 starts late, and asks before ripping since some drives stall reading that area. It also works for WAV, MP3 and OGG-only rips now
* ripcd: removed a GNU-only `\|` from a sed pattern, which broke the rip quality line on non-GNU sed
* ripcd: checkpoint folder renamed to `~/.cache/ripcd/`, the old one is moved over
* ripcd: the save directory is made absolute, so the encoders can never read a path as an option
* media_transcode 10: config, logs and the in-library state folder renamed from `media-transcode` to `media_transcode`, old ones moved over on first run
* media_transcode: required commands checked before anything else, SIGHUP handled like Ctrl+C
* unpack: archives inside subfolders of an extracted archive are now found. Before, only the top level of what came out was checked
* unpack: new `-r` to search the subfolders of a directory you point it at
* unpack: deleting a finished set compared names without case, so unpacking `Foo.zip` also deleted an unrelated `foo.zip` next to it
* unpack: tar.zst goes through zstd instead of relying on tar to detect it, which BusyBox and older GNU tar can't
* unpack: passworded rar archives fail right away instead of waiting on a prompt
* 2mp3/2flac/2ogg: a file name with a colon, like `Intro: Live.flac`, made ffmpeg look for a network protocol and fail
* decode and ffile: on a terminal, control bytes in the output show as dots, so decoded or file-supplied escape sequences can't act on your terminal
* folder_encrypt: `.` and `..` work as targets, and `/` is refused
* file_encrypt: sets GPG_TTY so the terminal passphrase prompt works without a desktop pinentry
* shredfolder and cleandir: a folder name starting with `-` is passed to find as a path, not read as an expression
* cleandir: takes a directory argument
* use_my_zsh: every step of installing a zshrc checks its own result, so a failed copy no longer reports success
* bashrc: the prompt hook goes in front of an existing PROMPT_COMMAND instead of replacing it, so terminal integrations keep working
* README, maintenance.md and funchelp updated to match

Why: The scripts now follow the shell script rules in full, and a line-by-line review turned up the bugs above, several of which (pw_manager quitting, ripcd composers and hidden tracks, unpack's case-blind delete) were silent.

## 2026.11.04 - Backend overhaul, Security patches, New script

* Every script now runs in strict mode (`set -euo pipefail`), checks its required commands up front and lists the missing ones, uses printf instead of echo, and passes shellcheck with no warnings
* Removed the source-or-run dual mode. Sourcing a script would have pushed strict mode into your interactive shell, so every script now refuses to be sourced and leaves the shell alone
* Removed GNU-only flags: `stat -c`, `find -printf`, `sort -z`, `df -B1 --output`, `realpath -m`, `grep -m`, `grep -P`, `mktemp -p/-t`, `date -Iseconds`, `date +%N`, `od -t x1z`
* Renamed `pw-manager.sh` to `pw_manager.sh`. Its config and vault list paths are unchanged, so existing settings carry over
* New `use_my_zsh.sh`: installs zsh if missing (asks first), adds it to /etc/shells, installs the bundled zshrc for you and root with backups, sets zsh as the login shell, optional `-n` for new accounts and `-k` for the matching kitty theme
* zshrc and bashrc: prompt colors now come from the kitty themes, Kawaii Dark by default, any of the seven selectable with `ZSH_PROMPT_THEME` / `BASH_PROMPT_THEME`
* zshrc and bashrc: the prompt arrow turns red after a failed command (the old zshrc described this but never did it)
* zshrc: uses add-zsh-hook so other precmd hooks keep working
* zshrc and bashrc: the ls, grep and cp aliases are only set when the tool supports them, so a machine without rsync keeps a working cp
* bashrc: security fix. The git branch name was pasted into PS1, and git allows `$(` in branch names, so cloning a repo with a crafted branch and cd'ing into it ran a command. The branch now goes in by reference
* bashrc: only runs in interactive shells, so scp/rsync sessions don't hit bind warnings
* funcupdate: also deploys zshrc and bashrc, leaves the current install alone if the clone fails or is empty, no longer depends on `find -lname`
* file_encrypt: data loss fix. If the output file already existed and gpg failed or you declined its overwrite prompt, the script deleted that existing file. It now refuses to start when the output exists
* folder_encrypt: bulk mode fix. The delete prompt read from the same stream as the folder list, which swallowed the rest of the list, so -R only ever handled the first folder
* folder_encrypt: encryption streams tar into gpg, so no plaintext archive is written to disk anymore
* folder_encrypt: decryption finishes into a temp file before extracting, and refuses to extract over an existing folder
* folder_encrypt: a second -R run no longer sweeps earlier .gpg archives into loose_files and encrypts them again
* pw_manager: passphrases reach gpg through a pipe instead of a here-string, which older bash writes to a temp file
* pw_manager: RAM storage detection reads /proc/mounts and also accepts $XDG_RUNTIME_DIR
* pw_manager: clipboard tool picked by session type (wl-copy on Wayland, xclip/xsel on X11)
* pw_manager: only .txt files count as entries, so editor backup or swap files don't show up as entries
* pw_manager: a wrong password goes back to the menu instead of re-executing the script
* pw_manager: Q is no longer used as a vault letter, since it clashed with Quit
* pw_manager: empty passwords are refused when creating a vault or an export
* ripcd: success rate counted each format as a track, so two formats could show 200%. It now counts tracks that finished in every format
* ripcd: a failed track no longer gets skipped on resume; the checkpoint stops at the first failure, and is removed after a clean rip so the next disc doesn't offer a bogus resume
* ripcd: the CUE sheet is written for the whole disc after ripping (a resumed rip used to get a partial one), and quotes in titles no longer break it
* ripcd: checkpoint and stats JSON are built with jq, so quotes in titles can't produce broken JSON. Stats now include real per-session results
* ripcd: a resumed rip appends to the log instead of wiping it
* ripcd: fixed the cover art selection filter, which returned nothing when no image was marked as front
* ripcd: missing MusicBrainz titles fall back to "Track N" instead of empty file names
* ripcd: flac overwrites a half-written file left by an interrupted run instead of failing on it
* ripcd: the output file listing no longer parses ls, so names with spaces show in full
* media_transcode: strict mode with an EXIT handler that removes partial output and returns WIP sources if anything fails unexpectedly
* media_transcode: lock inode check uses bash's -ef on the open descriptor instead of stat
* media_transcode: sorting works on index numbers, so paths with tabs or newlines can't break the order
* unpack: collects each directory listing before unpacking, so files created or deleted mid-run can't be processed twice or reported missing
* system_update: zypper uses `up` on Leap and SLES and `dup` only on Tumbleweed, Slowroll and MicroOS, and runs non-interactively so `zypper remove` can't hang
* system_update: uses apt-get, and only when dpkg is present too (old Java installs ship an unrelated tool called apt), xbps updates itself first, apk only cleans a cache that exists, revdep-rebuild only runs if installed
* system_update: every log line gets its own timestamp, and logged runs show output on screen as well as in the log
* system_update: AUR and per-user Flatpak run through runuser when available, with the right HOME
* 2ogg: the default 500k Vorbis target failed on mono files. It now scales to the channel count
* 2mp3 and 2flac keep embedded cover art as-is; 2ogg drops it instead of trying to encode it as video
* shredfile and shredfolder refuse symlinks, since shred would wipe the target and only remove the link. shredfolder stops before deleting the folder if any file failed to shred, and refuses /, . and ..
* moveav: never overwrites a file in the destination folder, adds a few more extensions (heic, avif, jxl, opus, aiff, ts, m2ts)
* ffile: raw head/tail output limited to the first and last 4 KiB with non-printable bytes shown as dots, so binaries can't spew escape codes or gigabytes into the terminal. The python entropy fallback reads in chunks instead of loading the whole file
* decode: an input like `-n` or `-e` was eaten by echo as an option and decoded to nothing; very long numeric HTML entities no longer overflow
* scrmgr list and wipe exit 0 when there are no sessions, instead of screen's non-zero status
* ufw_tui: validates ports, IPs and rule numbers before calling ufw, and a failing ufw command no longer drops you out of the menu

Why: Bring every script in line with the shell script rules (strict mode, portable flags, printf, upfront dependency checks, underscore names), and fix the bugs the audit turned up along the way, a few of which could lose data or run commands.
