# Changelog

Format: [Better Changelogs](https://github.com/NullAngst/Better_Changelogs)

## 2027.01.01 - Settings screen for pack

* Added a settings screen to pack, like the one in media_transcode. `pack` with nothing after it opens it, and typing a number changes that setting: what to pack, compression, threads, encryption, splitting, both checksums, where the archive goes, what happens to the original, and the tools' output. It used to print the help and stop. Without a terminal it still does, so nothing changes for scripts.
* Added the estimated size and time to that screen, for the compression that's picked.
* Added options as a way to fill the screen in, so `pack -f -o /mnt/usb` opens it with those set.
* Added a second look at everything when you press Enter, since the screen can stay open for hours. Something that's gone by then is taken off the list, and nothing starts until you press Enter again.
* Added 44 checks to `tests/pack_test.sh` for it.

Why: Setting more than one thing meant knowing the flags, and there was no way to see all the answers together before it started.

## 2027.01.01 - New command, pack

* BREAKING: unpack no longer puts a folder inside a folder of the same name. An archive that only holds `docs/` used to come out as `docs/docs/`, and now it's `docs/`. The same goes for a single file. If you have a script that looks in the inner folder, take one level off its path.
* SECURITY: unpack refuses zpaq archives with `../` in their file names, since zpaq follows those out of the folder it's told to use.
* Added `pack`, which packs a file or folder with zpaq (smallest) or with xz or bzip3 (fast), and shows an estimated size and time for both before you pick.
* Added a check to pack that unpacks the finished archive and compares it with the original. Only then does it ask about deleting, and it keeps an original that changed in the meantime.
* Added checksums to pack: one for every file inside the archive, and one for the archive itself. It asks about both.
* Added `-e` to pack to encrypt with a password, and `-s SIZE` to split into parts.
* Added tar.zpaq, tar.bz3 and bz3 to unpack, along with what `pack -e` makes.
* Added checking of pack's checksums to unpack. If something doesn't match, it names the files and keeps the archive.
* Added `tests/pack_test.sh`, which packs and unpacks real files in every mode. CI runs it.
* Changed unpack to join parts like `docs.tar.xz.001` by itself instead of with 7z, and to say which one is missing.
* Changed unpack to keep the exact permissions of files in tar.xz archives, where your umask used to take some away.

Why: unpack had nothing to go with it for making archives, and deleting the original by hand meant trusting the archive without checking it.

## 2027.01.01 - media_transcode stops rejecting good files on ffmpeg 7 and 8

* Fixed media_transcode and media_transcode_podman rejecting files that were shrinking fine. ffmpeg 7.0 and 8.0 report the time of the track that's furthest behind, so with subtitle tracks that only have a few lines, the size projected at 10% and 25% came out several times too big. When the time stands still, the scripts now work out the position from the frame count. Nothing changes on ffmpeg 6.1 and 9.0, which don't do this.
* Fixed the progress line sitting still on those files, along with its speed and time left.
* Changed the early stop for those files to need a projection a quarter past the limit, since the frame rate a file claims can be off by that much. The size cap on ffmpeg is the same as before.
* Added 22 checks to `tests/media_transcode_test.sh` for it.
* Added what the scripts read from ffmpeg's progress output to `maintenance.md`.
* Changed both scripts to version 19.

Why: A file that shrinks to 57% of its size was stopped at 10% as too big and put on the no-gain list, which later runs skip. If you ran either script on ffmpeg 7 or 8, delete `.media_transcode/no-gain.list` in the folder you scanned to have those files tried again.

## 2027.01.01 - media_transcode uses smaller files that lost extra tracks

* Added `--use-if-cleaned yes|no` to media_transcode and media_transcode_podman, also as a question under "Give up at" in the settings screen and as `USE_IF_CLEANED` in profiles. With `yes`, a file that loses at least one audio or subtitle track to the language options is used at any size below the original's, even past `--give-up-at`. A new file that isn't smaller is never used, and files with nothing to leave out still go by `--give-up-at`. `no` is the default and works as before.
* Added a retry for files an earlier run put on the no-gain list. With `--use-if-cleaned yes`, the ones it applies to get one more try. If the new file still isn't smaller, the list says `100%` after the name and they stay skipped.
* Added a `Size` line to the plan for files it applies to, so a dry run shows which ones. The result line says when a file was only used because of it, like `(94%) in 00:00:12; over 90%, used since 10 track(s) were left out`.
* Added 40 checks to `tests/media_transcode_test.sh` for it.
* Changed both scripts to version 18.

Why: A file with ten audio tracks that came out at 91% was thrown away, and the original stayed with every track still in it.

## 2027.01.01 - media_transcode toggle for the default audio track

* Added `--keep-default-audio yes|no` to media_transcode and media_transcode_podman, also as a question under "Languages" in the settings screen and as `KEEP_DEFAULT_AUDIO` in profiles. `yes` is the default and works as before. `no` keeps only tracks in the listed languages or with no language tag.
* Added a new default for files whose default track is left out: the first kept track marked default, then the first in a listed language, then the first untagged one. The plan line says so, like `default is now eng (was jpn)`.
* Added 20 checks to `tests/media_transcode_test.sh` for it.
* Changed "Languages" in the settings screen to show the choice, like `audio eng + default track` or `audio eng only`.
* Changed both scripts to version 17.

Why: Some libraries should only have the listed languages, without the original audio of foreign films.

## 2027.01.01 - media_transcode keeps the default audio track

* Changed media_transcode and media_transcode_podman to keep the default audio track in any language, and to keep it as the default. That's the first track marked default, or the first audio track if none is. The plan line says so, like `Audio : 2 copied, 1 left out (fre), default track kept (jpn)`.
* Changed both scripts to version 16.
* Fixed subtitles turning on by themselves in new files. When a file had two or more subtitle tracks left and none was marked default, ffmpeg marked the first one.
* Added 20 checks to `tests/media_transcode_test.sh` for both.

Why: With the default languages, a Japanese film with an English dub lost its Japanese audio.

## 2027.01.01 - MB sizes in media_transcode, docs in the Better Changelogs layout

* Added sizes in MB to `--larger-than` in media_transcode and media_transcode_podman, like `--larger-than 700MB`. It works in profiles and the settings screen too. MB means MiB (1024 x 1024 bytes), the same way a plain number still means GiB. `M` and `MiB` work, and so do `GB`, `G` and `GiB`.
* Added 40 checks to `tests/media_transcode_test.sh` for sizes in MB and GB, sizes that should be refused, and shrinking 1080p to 480p.
* Added a 480p example to `--help` and `media_transcode_podman_README.md`.
* Changed both scripts to version 15.
* Changed the older entries in this file to start with a plain verb or a label. Every entry and date is still here. Five headers that only said things like "Bug fixes" now say what changed.
* Changed `maintenance.md` to the Better Changelogs layout, with a "Last checked" date at the top.
* Changed the README's setup headings to match the template, and added the license.

Why: The cutoff could only be given in GiB, which is awkward for a folder of 1080p files that are each just under 1 GB.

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

## 2026.12.20 - sudo finds the installed commands

* Added a small `sudo` function to bashrc and zshrc, so `sudo system_update` (or `sudo funcupdate`, `sudo ufw_tui`, `sudo use_my_zsh`, or any of these scripts) works on distros whose sudo `secure_path` leaves out `/usr/local/bin` and `~/.local/bin`. It hands sudo the full path when the command is a symlink into a shell_functions folder. Anything else, a path, or a command after an option like `-u` goes to sudo untouched. It also covers a machine still running copies from before the scripts asked sudo themselves, which say "this must be run as root" and can't be reached through sudo.
* Added a warning to funcupdate, after a system-wide update, when the user who ran sudo still has a per-user install in `~/.local/bin`. The rc files put that folder first on PATH, so those links keep running the old copy and the update never shows up. The warning names the commands and gives the command that removes them.
* Added the stale per-user install, the "this must be run as root" message from old copies, and copying the new rc file over your own to the README.
* Added `tests/sudo_wrapper_test.sh`, which checks the wrapper in interactive bash and zsh with a fake install and a fake sudo. Four of its cases fail on the old rc files. CI runs it.

Why: `sudo system_update` still failed with "command not found" on a machine with an older install. The scripts' own fix only helps once they're updated, and typing sudo first is habit, so the shell now handles it.

## 2026.12.17 - Security patches

* SECURITY: AppImageContain no longer lets a sandboxed app read any file you can read, which it could from its second run on. Its home is the container folder, so it can write to `.appimage_contain/` inside it, and bwrap follows symlinks in the paths it binds. An app that swapped `machine-id` for a symlink to, say, `~/.ssh/id_ed25519` got that key as `/etc/machine-id` on the next run. Swapping the `app` folder or `.appimage_contain` itself for a symlink worked the same way.
* SECURITY: AppImageContain stops the run with a message when `.appimage_contain` or `app` is a symlink, and replaces a `machine-id` that isn't a plain file with a new one. Writing a new `machine-id` removes whatever is there first, so a dangling symlink can't redirect the write outside the folder.
* SECURITY: AppImageContain `-u` refuses to swap through a symlinked `.appimage_contain`, where its moves and deletes would have landed somewhere else.
* SECURITY: AppImageContain skips a share that no longer leads where it was saved, with a warning. The app can put a symlink in the way of a share inside its own folder. `share-=PATH` also matches the path as saved, so such a share can be removed.
* Fixed vmv leaving emptied folders behind when a source folder's name starts with `-`. find read the name as an option.
* Fixed "Start over" in ripcd losing `-v`, and failing when the file had no executable bit. It now runs the script through bash with the original flags.
* Fixed pw_manager turning flow control on when it exits, even for a shell that had it off for its own Ctrl+S. It now puts the terminal back the way it was.
* Added checks for each of the AppImageContain fixes to `tests/appimage_contain_test.sh`, run in real sandboxes. Nine of them fail on the old script.

Why: A full review of the repo. The AppImageContain hole defeats the point of the sandbox, and it was confirmed by having a test app read a file outside its folder. The rest were reproduced before fixing.

## 2026.12.17 - Scripts ask sudo for root themselves

* Fixed funcupdate, system_update, ufw_tui and use_my_zsh being out of reach on distros whose sudo `secure_path` leaves out `/usr/local/bin`, like RHEL and its clones. funcupdate said "Run it with sudo", and `sudo funcupdate` then failed with `command not found`. The only way through was `sudo su`. Started as a regular user, they now re-run themselves through sudo by full path and pass their arguments along. If sudo isn't installed, each one says so and stops, as before. use_my_zsh still finds "you" the same way, since going through sudo sets `SUDO_USER`.
* Changed the usage lines, funchelp and the README to say to run them without `sudo`. The README covers running an older funcupdate once by full path: `sudo /usr/local/bin/funcupdate`.
* Added `tests/sudo_reexec_test.sh`, which checks that all four hand sudo the right command with a fake id and a fake sudo, and that `funcupdate -u` never asks for root. CI runs it.

Why: On those systems the error message pointed at a command that could not work, so updating needed a root shell.

## 2026.12.13 - Profile editing, track languages, early give-up

* BREAKING: media_transcode and media_transcode_podman keep only English audio and subtitle tracks by default. To keep every track, use `--audio-languages "" --subtitle-languages ""`. Settings screen items 10 to 16 move to 11 to 17.
* Added `--audio-languages` and `--subtitle-languages` (settings screen item 10, "Languages"): keep only tracks in the listed languages. Untagged and `und` tracks are always kept. If no audio track is in a listed language, all audio is kept. `en`, `eng` and `english` all match, as do the bibliographic and terminology codes (`ger`/`deu`). The plan line says what was left out, like `Audio : 2 copied, 9 left out (fre,ger,ita)`.
* Added `--list-profiles`, which prints each profile and the folder it scans.
* Added `--show-profile NAME`, which prints every setting in a profile as a flag, with `*` where it differs from the default.
* Added `--edit-profile NAME --quality 22 ...`, which changes those settings in the profile, prints what changed, and saves. `-n` shows the changes without saving.
* Added `--edit-profile NAME` on its own, which opens the settings screen on that profile. Enter saves back to it without starting a run, and `q` asks before throwing away changes. Settings that would stop a run are listed, and saving anyway is allowed.
* Added `--remove-profile NAME`, which removes a profile, asking first unless `--yes` is given.
* Added a profiles line to the settings screen: `l` load, `e` edit, `s` save, `r` remove. `l` and `e` list the profiles numbered and take a number or a name. Loading starts from the defaults, so the screen then shows exactly that profile. `e` edits in place: Enter saves and returns to the screen, `q` returns without saving.
* Added how to see, change, rename and remove profiles to `media_transcode_podman_README.md`, from the command line and from the settings screen.
* Added an early give-up: at 10% and 25% of the way through, the final size is projected from progress. If it reaches `--give-up-at`, the encode stops, the original is kept, and the file goes on the no-gain list. Before, a file only stopped when it actually reached the limit, which for a file on track for 40 GiB from 15 GiB meant about a third of the encode.
* Added `tests/media_transcode_test.sh`, 48 checks with real encodes on generated clips, for both scripts (the podman one through a stand-in podman that refuses unmounted paths): languages, early give-up, HDR tags, kill, profile commands, old flags, dry runs. CI installs ffmpeg and runs it.
* Changed `kill <pid>` to stop a run within seconds, like Ctrl+C. Encodes run in the background with the progress meter on a FIFO, so signals reach the script's handlers at once instead of after the whole file (99 seconds against 6 in testing). The header shows the command next to "Stop now".
* Changed both scripts to version 13.

Why: Changing one setting in a profile meant reloading it, saving it again under the same name with a dry run, or editing the .conf file by hand, and none of it showed what had changed. Blu-ray rips carried up to 11 audio and 17 subtitle tracks, most of them not wanted. A 4K AV1 file ran for about half an hour before the size check stopped it. A plain kill waited for the current movie to finish. And until now nothing tested media_transcode beyond shellcheck.

## 2026.12.12 - GPU decode works on newer ffmpeg

* Fixed GPU decode in media_transcode and media_transcode_podman with ffmpeg 7.1 and newer. Those versions treat `-colorspace` and `-color_range` as something the filter chain must deliver. With frames still on the GPU after scale_vaapi or scale_cuda, ffmpeg inserted a converter that can't run there ("Impossible to convert between the formats supported by the filter 'Parsed_scale_vaapi_0' and the filter 'auto_scale_0'"), so every file fell back to CPU decode. The filter chain now ends with `setparams` carrying the same values, which declares them without converting.
* Fixed `media_transcode_podman_README.md` claiming that the Vulkan device path makes libplacebo work in the linuxserver image. Its libplacebo (7.360.1) is older than API 365, which the image's ffmpeg needs before it can share its device, so HDR goes through zscale until the image updates libplacebo. Troubleshooting covers that and the GPU decode error.
* Changed the warning in both scripts when libplacebo fails its start-up test both ways. It gives both reasons (on its own, and with ffmpeg's Vulkan device).

Why: The first run on real hardware showed every file falling back to CPU decode, and libplacebo failing in the image for a second reason the first fix didn't cover.

## 2026.12.12 - New command, media_transcode_podman

* Added `media_transcode_podman`: media_transcode with ffmpeg and ffprobe run from a podman image (`lscr.io/linuxserver/ffmpeg:latest` by default). It's for distros whose ffmpeg or Mesa leave out HEVC, like openSUSE, so AMD and Intel GPU encoding works without third-party repos or compiling.
* Added isolation for it: each call is a throwaway `podman run --rm` with no network, `/dev/dri` passed in with the user's groups, and only the input, output, archive, temp and in-progress folders mounted at the same paths. The image's entrypoint is skipped, since it prints to stdout and switches users by file owner.
* Added image updates to it: it pulls the image at the start of each run, and falls back to the copy on disk if the pull fails. `--nice` is applied inside the container.
* Added a profile folder of its own for it: it keeps its profiles in `~/.config/media_transcode_podman/` and copies media_transcode's profiles there on first run. It shares the library lock folder with media_transcode, so both can run on one library.
* Added `media_transcode_podman_README.md`: setup, every option explained, and how to make, copy, combine and schedule profiles, with examples.
* Fixed HDR in both scripts on libplacebo builds that can't load Vulkan by themselves (the linuxserver image's is one). They now get a Vulkan device from ffmpeg. With vaapi, the Vulkan device is derived from the VAAPI one, so frames go back to the encoder without a copy through the CPU. A start-up test checks the whole chain and falls back to zscale if any part fails.
* Fixed both scripts throwing away ffmpeg's reason when GPU decode fails and the CPU retry works. The run prints it, writes it to the run log, and keeps the ffmpeg log as `..._gpu_decode_failed.log`.
* Changed `--tonemap-curve auto` on libplacebo to mean bt.2390, in both scripts. libplacebo's own default put HDR reference white at about 66% of SDR white in testing, bt.2390 at about 85%.

Why: On openSUSE, AMD GPU encoding needed an ffmpeg and Mesa from somewhere else, and a podman image is the one source that needs no third-party repo, compiling or distrobox. Keeping it as its own script leaves media_transcode free of podman. A test run in the container showed libplacebo failing to load Vulkan, which would have sent every UHD HDR file through slow CPU tone mapping, and GPU decode failing with no way to see why.

## 2026.12.11 - AppImageContain features, tests and CI

* SECURITY: AppImageContain no longer lets `/` pass the folder-safety check. bash doesn't match `"${1%/}"/*` when the expansion is empty, so `/` was treated as a safe folder.
* Added shared folders and files to AppImageContain with `share+=PATH[:rw]` (read-only unless `:rw`), `share-=PATH` and `share=`, or `-S` when making a container. They show up at the same path as outside, and a missing one is skipped with a warning.
* Added per-container environment variables (`env+=KEY=VALUE`) and app arguments (`arg+=ARG`) to AppImageContain, applied on every launch and from menu entries.
* Added `dbus=on` (or `-b`) to AppImageContain. It gives a filtered session bus through xdg-dbus-proxy that only reaches org.freedesktop.ScreenSaver and org.freedesktop.Notifications, so games can keep the screen awake. The proxy stops when the app does.
* Added list editors for shares, environment and arguments to AppImageContain's edit menu. Adding a container from the menu also asks about D-Bus and one shared folder.
* Added `tests/appimage_contain_test.sh`: unit tests for the ELF reading, names, settings, the folder-safety check and the settings file, plus real sandbox runs of a fake AppImage that check what it can and can't see.
* Added a Checks workflow to GitHub Actions. It runs shellcheck on every script and runs the tests on pushes to main and pull requests. It builds and releases nothing.

Why: Using it on real games showed a disc image had to be copied into every container, Wayland and Electron settings had to be typed on every launch, and the screen could lock during controller-only play. The repo had no automated checks, and the first test run found the `/` bug.

## 2026.12.11 - New command, AppImageContain

* Added `AppImageContain`, which runs AppImages in a bubblewrap sandbox that sees one folder of yours. That folder becomes the app's home.
* Added unpacking without running anything: it uses unsquashfs at the offset the AppImage runtime uses, so nothing from the AppImage runs on the host. Without unsquashfs, or for non-squashfs AppImages, the AppImage's own extractor runs in a sandbox with no network.
* Added two profiles to it: app (screen, sound, GPU) and gaming (adds controllers through /dev/input, hidraw and udev).
* Added per-container settings for network, X11, profile and a menu entry, from the menu or with `-e NAME key=value`. Network off leaves only loopback.
* Added a menu, opened by running it with no arguments, to run, add, edit or remove containers.
* Added `-u` and `-d` to it. `-u` swaps in a new AppImage and keeps everything else. `-d` takes a container off the list and out of the applications menu, then asks before deleting its folder.
* Added a machine-id of its own, a cleared environment and no D-Bus for each container.
* Added it to funchelp, the README and maintenance.md.

Why: An AppImage runs as you with your whole home folder open to it. Games from small projects get run without anyone auditing them, so now they get a folder of their own and nothing else.

## 2026.12.10 - media_transcode UX overhaul

* DEPRECATED: The old media_transcode flags and profile keys still work, but will be removed. Old flags print the new name, a profile with old keys says so when it loads, and saving it again writes the new keys. The README has the full old-to-new table.
* Added `--x265-preset`, `--x265-params`, `--nvenc-preset` and `--extensions`. Before, those needed `--set`. Every key has a flag now, and every flag is its profile key with dashes (`--max-height` is `MAX_HEIGHT`).
* Changed the option names so each says what it does: `--input-dir`, `--larger-than`, `--max-height`, `--bit-depth`, `--give-up-at`, `--output-dir`, `--output-suffix`, `--originals keep|archive|delete`, `--archive-dir`, `--temp-dir`, `--in-progress-dir`, `--gpu-decode`.
* Changed `--audio` plus `--audio-codec` into one option, `--lossless-audio keep|eac3|aac|opus`.
* Changed `--profile` to take a name or a path to a .conf file, replacing `--config`.
* Changed `--help` to start with examples, grouped by question: which files, how to encode, HDR, where files go.
* Changed the settings screen to the same groups, with labels matching the flags. Validation errors name the menu label and the flag, so they read the same from the menu and from cron.
* Changed the default for originals to keeping them. The old default moved them to an archive dir that had no default, so a first run without a profile couldn't start.
* Changed `--skip-codecs` to take h265, x265, x264 and avc as well as ffprobe's names. `--extensions` takes commas and leading dots.
* Changed `--tonemap-curve auto` on the zscale backend to mean mobius instead of hable. Measured on a 1000-nit master, hable put HDR reference white (203 nits) at 76% of SDR white and 100 nits at 62%, which is why converted files looked dim. Mobius puts them at 92% and 84%. `--tonemap-curve hable` still gets the old look, with more highlight detail. libplacebo's `auto` is unchanged.
* Changed the Ctrl+C and error cleanup to share one function, so they can't drift apart.
* Changed media_transcode to version 12.
* Fixed Ctrl+C, or an error, leaving a partial copy behind while an original was being copied to the in-progress dir (WIP dir) on another filesystem. Every later run skipped that file as "already in the WIP dir". Partial copies from any move are now removed, as long as the source still exists.
* Fixed the timestamp on archived files that clash with an existing name. It went in the wrong place when a folder name had a dot and the file had no extension.

Why: The old option names were too much alike to use without the help open (`--min-size` vs `--max-ratio`, `--scratch` vs `--wip`, `--archive` vs `ORIGINALS=move`), and flag names didn't match profile keys. The partial-copy bug could strand a file in the in-progress dir until someone deleted it by hand. Tone mapped files on zscale came out noticeably darker than the source looked.

## 2026.12.01 - New command, sort_by_type

* Added `sort_by_type`, which pulls files out of the subfolders of a directory into Category/extension folders (Audio, Video, Images, Text, Documents, Archives, Other), like Video/mkv or Audio/flac. It never overwrites: name clashes get `_1`, `_2`, ... suffixes, and the dry run shows the same names a real run would use. Files already inside the category folders are skipped, so a rerun only sorts new files.
* Added its depth flag `-d` (default 1, 0 for unlimited), plus `-l` loose files, `-a` hidden files, `-c` copy, `-n` dry run, `-r` remove emptied folders, `-q` quiet.
* Added a fallback to `file --mime-type` for unknown or missing extensions. They go to Other when `file` isn't installed.
* Added it to funchelp, the README and maintenance.md.

Why: Moveav only sorts one folder in place. Flattening a folder full of folders and splitting it by type and extension had to be done by hand.

## 2026.11.25 - media_transcode HDR support

* BREAKING: media_transcode tone maps HDR10, HLG, HDR10+ and Dolby Vision files to SDR BT.709 instead of skipping them, and gamut maps BT.2020 SDR files to BT.709. To leave them alone as before, use `--hdr skip`. Advanced moves from menu item 15 to 16.
* Added two tone mapping backends: libplacebo (GPU through Vulkan, reads HDR10+ and the Dolby Vision RPU) and zscale + tonemap (CPU). `auto` tests libplacebo at start and falls back to zscale with the reason printed.
* Added the settings `HDR_MODE` (tonemap/skip), `TONEMAP_BACKEND` (auto/libplacebo/zscale) and `TONEMAP_CURVE` (auto/hable/mobius/reinhard/bt.2390/spline), as flags `--hdr`, `--tonemap-backend`, `--tonemap-curve` and menu item 15.
* Added limits for files that can't be converted safely. Dolby Vision without an HDR10/HLG base layer (profile 5) is only converted with libplacebo, always with CPU decode, and skipped and logged otherwise. BT.2020 files with no transfer tag are still skipped and logged, since they could be HDR or SDR.
* Added metadata stripping. Converted files are encoded through `-filter_complex`, have HDR and Dolby Vision frame metadata stripped, and get `-dolbyvision 0` on encoders that know it. ffmpeg 6.1 otherwise copies the source's mastering display and light level metadata onto the SDR output.
* Added GPU decode for HDR files with GPU encoders. Frames download to system memory for tone mapping, and a failure retries with CPU decode as before.
* Changed the verify step to fail a converted file whose output isn't tagged bt709 or still carries HDR / Dolby Vision metadata, so the original is kept.
* Changed the skip messages and the HDR log to say why a file was skipped. The summary counts how many outputs were converted to SDR, and the marker tag records the backend.
* Changed media_transcode to version 11.
* Fixed negative sizes printing as raw byte counts, e.g. "saved -841278 B" when outputs grew.

Why: HDR sources had to be converted by hand. Tone mapping in the script makes them part of the normal batch, and the metadata stripping plus the verify check keep an SDR file from going out tagged as HDR.

## 2026.11.25 - Backend overhaul, security patches

* SECURITY: decode and ffile show control bytes in their output as dots on a terminal, so decoded or file-supplied escape sequences can't act on your terminal.
* Added `-h` / `--help` to every script, and changed flag parsing to getopts everywhere (long options like `--help` go through getopts too).
* Added `-u` / `--user` to funcupdate. It deploys to `~/.local` for Option A installs, which had no updater before.
* Added updates through `transactional-update dup` to system_update on openSUSE MicroOS, Aeon and Kalpa (read-only root).
* Added Solus (eopkg) to system_update. It also removes unused Flatpak runtimes, and uses `nixos-rebuild switch --upgrade` on NixOS.
* Added `-r` to unpack, to search the subfolders of a directory you point it at.
* Added a directory argument to cleandir.
* Added locking for new pw_manager vaults (made directly or by CSV import) while they're being created. They also go on the known-vaults list.
* Changed the install directory from `lib/shell-functions` to `lib/shell_functions`, matching the repo. funcupdate removes the old directory and its symlinks.
* Changed the system_update and funcupdate log file to `/var/log/system_update.log`.
* Changed where pw_manager keeps its settings and known-vaults list, to `~/.config/pw_manager/`. Old files are moved over on first run.
* Changed ripcd's checkpoint folder to `~/.cache/ripcd/`. The old one is moved over.
* Changed media_transcode's config, logs and in-library state folder from `media-transcode` to `media_transcode`. Old ones are moved over on first run. It's version 10.
* Changed media_transcode to check for required commands before anything else, and to handle SIGHUP like Ctrl+C.
* Changed how pw_manager picks an editor: `$VISUAL`, then `$EDITOR` (arguments allowed, like `code -w`), then nano, then vi.
* Changed system_update to run its package cleanup (autoremove, depclean, orphan removal) only when the upgrade before it succeeded. A depclean after a half-finished Gentoo world update can remove things the system still needs.
* Changed the bashrc prompt hook to go in front of an existing PROMPT_COMMAND instead of replacing it, so terminal integrations keep working.
* Changed plain tests to `[ ]` instead of `[[ ]]` and `(( ))`. `[[ ]]` is left only where it does pattern matching, `(( ))` only for `for` loops.
* Changed root checks to `id -u` instead of bash's `$EUID`.
* Changed every command whose output gets parsed (df, ffmpeg -encoders/-filters, cdparanoia, pacman, getent) to run with `LC_ALL=C`.
* Changed trap handlers to carry both shellcheck codes (SC2317 and SC2329), so the scripts pass clean on shellcheck 0.9 through 0.11.
* Changed the README, maintenance.md and funchelp to match.
* Fixed funcupdate replacing a file in the bin directory that it didn't create. It skips that command with a warning.
* Fixed an `--ask` in EMERGE_DEFAULT_OPTS stalling an unattended system_update run. It passes `emerge --ask=n`.
* Fixed pw_manager quitting the whole program instead of going back to the menu when you closed a vault or typed a wrong password.
* Fixed pw_manager's vault list only working from some directories. Paths are stored absolute.
* Fixed arrow keys in pw_manager in terminals that send application cursor codes (ESC O A).
* Fixed pw_manager claiming a vault is open elsewhere when it's in a folder you can't write to. It says so now.
* Fixed pw_manager crashing when settings can't be saved. It shows a message.
* Fixed ripcd never finding composers. The lookup read a composer relation off the recording, but MusicBrainz keeps it on the work. It now follows recording to work to composer or writer. ripcd is version 6.1.
* Fixed ripcd never detecting a hidden track, since cdparanoia doesn't list a track 0. It now checks whether track 1 starts late, and asks before ripping since some drives stall reading that area. It also works for WAV, MP3 and OGG-only rips now.
* Fixed ripcd's rip quality line on non-GNU sed, which a GNU-only `\|` in a sed pattern broke.
* Fixed ripcd's encoders being able to read a path as an option. The save directory is made absolute.
* Fixed unpack missing archives inside subfolders of an extracted archive. Before, only the top level of what came out was checked.
* Fixed unpack deleting the wrong file. Deleting a finished set compared names without case, so unpacking `Foo.zip` also deleted an unrelated `foo.zip` next to it.
* Fixed unpack on tar.zst with BusyBox and older GNU tar, which can't detect it. It goes through zstd now.
* Fixed unpack waiting on a prompt for passworded rar archives. They fail right away.
* Fixed 2mp3, 2flac and 2ogg failing on a file name with a colon, like `Intro: Live.flac`, which made ffmpeg look for a network protocol.
* Fixed folder_encrypt with `.` and `..` as targets. `/` is refused.
* Fixed file_encrypt's terminal passphrase prompt without a desktop pinentry. It sets GPG_TTY.
* Fixed shredfolder and cleandir reading a folder name starting with `-` as a find expression. It's passed as a path.
* Fixed use_my_zsh reporting success after a failed copy. Every step of installing a zshrc checks its own result.

Why: The scripts now follow the shell script rules in full, and a line-by-line review turned up the bugs above, several of which (pw_manager quitting, ripcd composers and hidden tracks, unpack's case-blind delete) were silent.

## 2026.11.04 - Backend overhaul, security patches, new script

* BREAKING: Removed the source-or-run dual mode. Every script now refuses to be sourced, so run it as a command. Sourcing one would have pushed strict mode into your interactive shell.
* BREAKING: Renamed `pw-manager.sh` to `pw_manager.sh`, so use the new name. Its config and vault list paths are unchanged, so existing settings carry over.
* SECURITY: bashrc pasted the git branch name into PS1, and git allows `$(` in branch names, so cloning a repo with a crafted branch and cd'ing into it ran a command. The branch now goes in by reference.
* SECURITY: folder_encrypt streams tar into gpg, so no plaintext archive is written to disk anymore.
* SECURITY: pw_manager passes passphrases to gpg through a pipe instead of a here-string, which older bash writes to a temp file.
* SECURITY: ffile limits raw head/tail output to the first and last 4 KiB with non-printable bytes shown as dots, so binaries can't spew escape codes or gigabytes into the terminal. The python entropy fallback reads in chunks instead of loading the whole file.
* Added `use_my_zsh.sh`: installs zsh if missing (asks first), adds it to /etc/shells, installs the bundled zshrc for you and root with backups, sets zsh as the login shell, optional `-n` for new accounts and `-k` for the matching kitty theme.
* Added prompt colors from the kitty themes to zshrc and bashrc. Kawaii Dark is the default, and any of the seven can be picked with `ZSH_PROMPT_THEME` / `BASH_PROMPT_THEME`.
* Added zshrc and bashrc to what funcupdate deploys. It also leaves the current install alone if the clone fails or is empty, and no longer depends on `find -lname`.
* Added a few more extensions to moveav (heic, avif, jxl, opus, aiff, ts, m2ts).
* Changed every script to run in strict mode (`set -euo pipefail`), check its required commands up front and list the missing ones, use printf instead of echo, and pass shellcheck with no warnings.
* Changed zshrc to use add-zsh-hook, so other precmd hooks keep working.
* Changed the ls, grep and cp aliases in zshrc and bashrc to be set only when the tool supports them, so a machine without rsync keeps a working cp.
* Changed bashrc to run only in interactive shells, so scp/rsync sessions don't hit bind warnings.
* Changed folder_encrypt to finish decrypting into a temp file before extracting, and to refuse to extract over an existing folder.
* Changed pw_manager's RAM storage detection to read /proc/mounts and also accept $XDG_RUNTIME_DIR.
* Changed pw_manager to pick its clipboard tool by session type (wl-copy on Wayland, xclip/xsel on X11).
* Changed pw_manager to go back to the menu after a wrong password instead of re-executing the script.
* Changed pw_manager to refuse empty passwords when creating a vault or an export.
* Changed ripcd to write the CUE sheet for the whole disc after ripping (a resumed rip used to get a partial one). Quotes in titles no longer break it.
* Changed ripcd to build its checkpoint and stats JSON with jq, so quotes in titles can't produce broken JSON. Stats now include real per-session results.
* Changed ripcd to append to the log on a resumed rip instead of wiping it.
* Changed media_transcode to strict mode with an EXIT handler that removes partial output and returns WIP sources if anything fails unexpectedly.
* Changed media_transcode's lock inode check to bash's -ef on the open descriptor instead of stat.
* Changed unpack to collect each directory listing before unpacking, so files created or deleted mid-run can't be processed twice or reported missing.
* Changed system_update to use `zypper up` on Leap and SLES and `dup` only on Tumbleweed, Slowroll and MicroOS. It runs non-interactively so `zypper remove` can't hang.
* Changed system_update to use apt-get, and only when dpkg is present too (old Java installs ship an unrelated tool called apt). xbps updates itself first, apk only cleans a cache that exists, and revdep-rebuild only runs if installed.
* Changed system_update's log so every line gets its own timestamp. Logged runs show output on screen as well as in the log.
* Changed system_update to run AUR and per-user Flatpak updates through runuser when available, with the right HOME.
* Changed 2mp3 and 2flac to keep embedded cover art as-is. 2ogg drops it instead of trying to encode it as video.
* Changed shredfile and shredfolder to refuse symlinks, since shred would wipe the target and only remove the link. shredfolder stops before deleting the folder if any file failed to shred, and refuses `/`, `.` and `..`.
* Changed `scrmgr list` and `scrmgr wipe` to exit 0 when there are no sessions, instead of screen's non-zero status.
* Changed ufw_tui to validate ports, IPs and rule numbers before calling ufw. A failing ufw command no longer drops you out of the menu.
* Removed GNU-only flags: `stat -c`, `find -printf`, `sort -z`, `df -B1 --output`, `realpath -m`, `grep -m`, `grep -P`, `mktemp -p/-t`, `date -Iseconds`, `date +%N`, `od -t x1z`.
* Fixed file_encrypt deleting a file that was already there. If the output file existed and gpg failed or you declined its overwrite prompt, the script deleted that existing file. It now refuses to start when the output exists.
* Fixed folder_encrypt's bulk mode, `-R`, only ever handling the first folder. The delete prompt read from the same stream as the folder list, which swallowed the rest of the list.
* Fixed a second folder_encrypt `-R` run sweeping earlier .gpg archives into loose_files and encrypting them again.
* Fixed the prompt arrow in zshrc and bashrc, which now turns red after a failed command. The old zshrc described this but never did it.
* Fixed pw_manager listing editor backup and swap files as entries. Only .txt files count.
* Fixed pw_manager using Q as a vault letter, which clashed with Quit.
* Fixed ripcd's success rate counting each format as a track, so two formats could show 200%. It now counts tracks that finished in every format.
* Fixed ripcd skipping a failed track on resume. The checkpoint stops at the first failure, and is removed after a clean rip so the next disc doesn't offer a bogus resume.
* Fixed ripcd's cover art selection filter, which returned nothing when no image was marked as front.
* Fixed ripcd giving files empty names when MusicBrainz has no title. They fall back to "Track N".
* Fixed ripcd failing on a half-written file left by an interrupted run. flac overwrites it.
* Fixed names with spaces in ripcd's output file listing, which no longer parses ls.
* Fixed media_transcode's order breaking on paths with tabs or newlines. Sorting works on index numbers.
* Fixed 2ogg failing on mono files with the default 500k Vorbis target. It now scales to the channel count.
* Fixed moveav overwriting files in the destination folder.
* Fixed decode treating an input like `-n` or `-e` as an echo option and decoding it to nothing. Very long numeric HTML entities no longer overflow.

Why: Bring every script in line with the shell script rules (strict mode, portable flags, printf, upfront dependency checks, underscore names), and fix the bugs the audit turned up along the way, a few of which could lose data or run commands.
