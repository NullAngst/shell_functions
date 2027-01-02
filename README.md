# shell_functions

A set of Bash scripts for everyday terminal work on Linux (moving files, extracting archives, converting audio, shrinking video, encrypting files, updating the system), installed as plain commands that work the same from Bash or Zsh, plus my zsh and bash configs and a script that sets zsh up for you.

## How it works

Every `.sh` file in this repo is a standalone script with a `#!/usr/bin/env bash` shebang. They get copied into one directory, and each one is symlinked onto your `PATH` under its command name, so `vmv.sh` becomes `vmv`. Since they always run under bash via the shebang, your interactive shell doesn't matter. Zsh users install them exactly like Bash users do.

Every script:

- runs in strict mode (`set -euo pipefail`)
- checks for the tools it needs before doing anything and names the missing ones
- takes `-h` or `--help`
- sticks to portable bash 4.4+ and POSIX tool flags, so it runs on any distro, not only GNU userlands
- refuses to be `source`d, since strict mode and `exit` would leak into your shell

One file can provide more than one command. `audio_convert_functions.sh` declares `# COMMANDS: 2mp3 2flac 2ogg` in its header, so the install step makes three symlinks to it and the script picks what to do from the name it was called by. Running `./audio_convert_functions.sh` directly isn't valid, use one of the three names.

Every command is the file name without `.sh`, unless the file has a `COMMANDS:` line. File names use underscores, never hyphens.

## File commands

| File | Command | What it does | Needs |
|---|---|---|---|
| `vmv.sh` | `vmv` | Verbose move via `rsync`. Removes source files as they transfer, then deletes source directories left empty. Refuses to move something to where it already is. `vmv <src> [src...] <dest>` | `rsync` |
| `vcp.sh` | `vcp` | Verbose copy via `rsync`, skipping files that already exist at the destination. `vcp <src> [src...] <dest>` | `rsync` |
| `pack.sh` | `pack` | Packs a file or folder into the smallest archive it can, checks it by unpacking it again, then asks if you want the original deleted. `pack` alone opens a screen with all the settings, and `pack <path> [more...]` asks as it goes: smallest (zpaq) or fast (xz or bzip3), checksums inside, a checksum of the archive. `-e` encrypts, `-s 700MB` splits. See below. | `tar`, `zpaq` for smallest, `xz` and/or `bzip3` for fast, `gpg` only for `-e` |
| `unpack.sh` | `unpack` | Extracts archives into a folder of their own, then deletes the source on success. An archive that only holds a folder or file with its own name comes out without the extra folder around it. Checksums from `pack` are checked without asking. Everything that comes out is searched, subfolders included, for archives inside archives. Handles tar, tar.gz/tgz, tar.bz2/tbz2/tbz, tar.xz/txz, tar.zst/tzst, tar.bz3, tar.zpaq, zip, rar, 7z, bare gz/bz2/xz/zst/bz3, what `pack -e` encrypts, and split sets (`.partN.rar`, `.rNN`, `.zNN`, `.zip.NNN`, `.7z.NNN`, `name.tar.001`). Given a directory it unpacks the archives directly inside it, `-r` searches its subfolders too. `-k` keeps sources, `-n` is a dry run, `-v` shows extractor output, `-d N` caps nesting depth (default 8). | `tar`, plus `gzip`/`bzip2`/`xz`/`zstd`/`bzip3`/`zpaq`, `gpg`, `unrar` or `7z`, and `7z`/`7zz`/`7za`, only for the formats it actually hits |
| `scrmgr.sh` | `scrmgr` | One entry point for GNU `screen`: `scrmgr start <name>`, `resume <name>`, `kill <name>`, `list`, `wipe`. Names have to match in full, so `kill web` never takes `webserver` down. | `screen` |
| `moveav.sh` | `moveav` | Sorts files into `images/`, `videos/`, and `audio/` subfolders by extension. `moveav [-R] [dir]`, `-R` sorts each subdirectory on its own. A name that's already taken gets a `_1`, `_2`, ... suffix instead of being overwritten. TypeScript files (`.ts`, `.mts`) stay where they are. | `file` (optional, without it TypeScript counts as video) |
| `shredfile.sh` | `shredfile` | `shred -vzu` on one file after a confirmation prompt. | `shred` (coreutils) |
| `shredfolder.sh` | `shredfolder` | `shred -vzu` on every file in a directory, then removes the directory, after a confirmation prompt. If any file fails to shred, the directory stays so you can see what's left. | `shred` (coreutils) |
| `ffile.sh` | `ffile` | Forensic file report: stat, md5/sha1/sha256/sha512/b2 checksums, lsattr, getfattr, getfacl, lsof, package ownership, hex header and tail, printable strings, exiftool metadata, binwalk signatures, byte entropy. A missing optional tool just means less output. | `file`, `stat`, `md5sum`, `du`, `od`, `dd`; optional: `exiftool`, `binwalk`, `xxd` or `hexdump`, `strings`, `getfattr`, `getfacl`, `lsof`, `ent` or `python3` |
| `cleandir.sh` | `cleandir` | Removes empty directories. `cleandir [-r] [dir]`, current directory by default, `-r` recurses. Leaves everything inside `.git` alone. | nothing extra |
| `sort_by_type.sh` | `sort_by_type` | Pulls files out of the subfolders of a directory and sorts them into `Category/extension` folders inside it: `Video/mkv`, `Audio/flac`, `Text/srt`, and so on. Categories are `Audio`, `Video`, `Images`, `Text`, `Documents`, `Archives` and `Other`, extension folders are lowercased, files with no extension go in `no_ext`, and `.tar.gz` style names stay together. Unknown extensions get sorted by what `file` says they are. `sort_by_type [-d N] [-l] [-a] [-c] [-n] [-r] [-q] [dir]`: `-d` sets how many levels down to look (default 1, `0` is unlimited), `-l` also sorts loose files in `dir` itself, `-a` includes hidden files, `-c` copies instead of moving, `-n` is a dry run, `-r` removes folders left empty, `-q` only prints the summary. A name that's already taken gets a `_1`, `_2`, ... suffix, and files already in the category folders are left alone, so reruns only sort new stuff. | `file` (optional, without it unknown extensions go to `Other`) |
| `audio_convert_functions.sh` | `2mp3`, `2flac`, `2ogg` | Converts audio with `ffmpeg`. A file converts next to itself. A directory batch-converts every audio file directly inside it (not recursive) into a `converted/` subfolder, skipping files already in the target format and never overwriting output. `-v` uses the top VBR mode for MP3/OGG instead of a fixed bitrate; FLAC ignores it. Cover art is kept for MP3 and FLAC. | `ffmpeg` |
| `funchelp.sh` | `funchelp` | Prints a summary of every command in this set and the aliases from the bundled rc files. | nothing extra |

`moveav` and `sort_by_type` sound alike but do different jobs. `moveav` sorts the files sitting in one folder into `images/`, `videos/` and `audio/` right there. `sort_by_type` flattens a folder of folders: it pulls everything up out of the subfolders and splits it by type and extension. DO A DRY RUN (`-n`) BEFORE RUNNING `sort_by_type -d 0` ON ANYTHING BIG. It moves files and there's no undo, so pointed at your home folder it flattens everything you own into `Category/ext` folders.

A heads up on `shredfile` and `shredfolder`: `shred` does not reliably wipe data on SSDs or on copy-on-write filesystems like Btrfs, since the overwrite can land on different blocks than the original data. Both prompts say so. Believe them. Both also refuse a symlink as the target, since shred would wipe what it points at and only remove the link. Both warn when a file has other names (hard links), since those lose their contents too, and `rsync --link-dest` backups are full of them. `shredfolder` won't touch `/`, your home folder, a folder that holds it, or the folder you're in.

## Bigger tools

| File | Command | What it does | Needs |
|---|---|---|---|
| `decode.sh` | `decode` | Prints every plausible decoding of one string: base64 (standard and URL-safe), base32, base85/Z85, hex, octal, decimal, binary, URL/percent, ROT13, ROT47, Atbash, HTML entities, and all 25 Caesar shifts. Schemes that don't fit are left blank. `decode '<string>'`, or `decode -- '<string>'` when it starts with `-`. On a terminal, control bytes in the output show as dots, so a decoded escape sequence can't mess with your terminal. | `basenc` (coreutils 8.31+) for Z85 |
| `file_encrypt.sh` | `file_encrypt` | GPG symmetric AES-256. `file_encrypt FILE` encrypts, `file_encrypt -D FILE.gpg` decrypts, to a file only you can read. Never writes over an existing file. Asks before deleting the source afterward. | `gpg` |
| `folder_encrypt.sh` | `folder_encrypt` | Tars and GPG-encrypts a folder, `-D` reverses it. Encryption streams tar straight into gpg, so no unencrypted archive touches the disk. `-R` is bulk mode: every subdirectory of the target is handled on its own (or every `.gpg` inside it, with `-D`), and loose files in the target get moved into `loose_files/` first so they aren't left out. Asks before deleting sources, and won't extract on top of a folder that already exists. A decrypt that fails leaves nothing behind. | `gpg`, `tar`, `gzip` |
| `pw_manager.sh` | `pw_manager` | Menu-driven password manager. Vaults are GPG-encrypted tar archives (`.gpg` single password, `.gpg2` two-layer, two passwords), unpacked to RAM (`/dev/shm` or `$XDG_RUNTIME_DIR`) while open. Search, add, and edit entries in a TUI, import/export CSV compatible with Bitwarden and KeePassXC, per-vault locking, rolling backups with a retention period. New vaults are added to the known-vaults list on their own. RAM can still end up in swap, so if that matters to you, encrypt your swap or use zram. | `gpg`, `tar`, `gzip`; `python3` for CSV; `wl-copy` (Wayland) or `xclip`/`xsel` (X11) for clipboard |
| `ripcd.sh` | `ripcd` | Interactive CD ripper. Pulls metadata, composers and cover art from MusicBrainz, supports multi-disc releases, offers to rip a hidden track before track 1, retries bad reads, resumes from the first failed track, writes a rip log, CUE sheet and checksums, and ReplayGain tags on FLAC. | `cdparanoia`, `curl`, `jq`, `eject`, `md5sum`; `flac` and `metaflac`, `lame`, or `oggenc` for the formats you pick |
| `media_transcode.sh` | `media_transcode` | Batch-shrinks large video to HEVC in MKV, with optional downscaling, on CPU (libx265), NVIDIA (NVENC), or AMD/Intel (VAAPI). `--larger-than` picks files by size, in GiB or in MB (`4`, `700MB`). HDR10, HLG, HDR10+ and Dolby Vision files are tone mapped to SDR BT.709 (libplacebo on the GPU through Vulkan, or zscale on the CPU), BT.2020 SDR files are gamut mapped to BT.709. `--hdr skip` leaves them alone and logs them instead. No arguments opens a settings screen; flags or a saved profile plus `--yes` run it unattended (cron, systemd). See `media_transcode --help`, which starts with examples. | `ffmpeg`, `ffprobe`, `md5sum`; `flock` if you run more than one instance on the same library; for HDR, an ffmpeg built with libplacebo (plus a working Vulkan driver) or libzimg |
| `media_transcode_podman.sh` | `media_transcode_podman` | The same tool as `media_transcode`, but ffmpeg and ffprobe run from a podman image (`lscr.io/linuxserver/ffmpeg` by default), so GPU HEVC encoding works on distros whose ffmpeg or Mesa leave HEVC out, like openSUSE. Each call is a throwaway `podman run --rm` with no network and only the folders it works on mounted. Same options and profile keys, plus `--ffmpeg-container`. Full guide with profile examples: [media_transcode_podman_README.md](media_transcode_podman_README.md). | `podman`, `crun`, an AMD or Intel GPU, your user in the `render` and `video` groups |
| `appimage_contain.sh` | `AppImageContain` | Runs AppImages in a bubblewrap sandbox that only sees one folder of yours, which becomes the app's home. `AppImageContain FILE DIR [-p gaming]` makes a container, no arguments opens a menu to run, add, edit or remove one. Network, X11, filtered D-Bus, shared folders, environment variables, app arguments and a menu entry are set per container. See below. | `bwrap`; `unsquashfs` (package `squashfs` or `squashfs-tools`), optional but recommended; `xdg-dbus-proxy` only for `dbus=on` |
| `system_update.sh` | `system_update` | Finds the native package manager (apt, dnf, yum, zypper, pacman plus yay/paru for AUR, apk, xbps, emerge, eopkg, or nix), runs its full upgrade, then its cleanup only if the upgrade went through, then updates Flatpak and Snap if they're installed. On read-only-root openSUSE (MicroOS, Aeon, Kalpa) it uses `transactional-update` instead. `-l` / `--log` also appends to `/var/log/system_update.log`. | root |
| `tmphost.sh` | `tmphost` | Points a domain and its `www` name at an IP you pick, in place of editing `/etc/hosts` by hand. `tmphost <domain> <ip>` adds the entry and takes it back out when you press Enter. `-k` leaves it in until `tmphost -c`, `-b` opens a throwaway browser window instead and leaves the hosts file alone. See below. | root, except with `-b`, which needs a Chromium-based browser |
| `ufw_tui.sh` | `ufw_tui` | Menu-driven front end for `ufw`: list, add, and remove rules, allow or deny by port (`80/tcp`) or source IP, set default policies, enable/disable/reload, or reset. | `ufw`, root |
| `use_my_zsh.sh` | `use_my_zsh` | Installs zsh if it's missing, makes it the login shell for you and root, and installs the bundled `zshrc` for both. See below. | root |
| `funcupdate.sh` | `funcupdate` | Pulls the latest scripts from this repo and redeploys them. `funcupdate` updates the system-wide install (Option B) and asks sudo for root itself, `funcupdate -u` the per-user one (Option A). `-l` / `--log` also keeps a log. | `git` |

## What you need

- Linux with bash 4.4 or newer. Your login shell can be Bash or Zsh, it doesn't matter since every script runs under bash.
- `git`, to clone the repo and for `funcupdate`.
- Whatever the "Needs" column lists for the commands you actually plan to use. Nothing is required up front. A command tells you what's missing when you run it.

I'm on Kubuntu, so in my case the common ones are `sudo apt install git rsync ffmpeg gnupg screen`. Package names vary, so check yours: openSUSE calls it `gpg2` instead of `gnupg`, for example.

## Install

Pick one option. Option A installs for just your user, Option B for everyone on the machine. Both use the same layout: scripts in a `lib/shell_functions` directory, command symlinks in a `bin` directory.

Every command below works when pasted into either Bash or Zsh.

### Option A: just your user

1. Clone the repo and step into it: `git clone https://github.com/NullAngst/shell_functions.git && cd shell_functions`
2. Make the directories: `mkdir -p ~/.local/lib/shell_functions ~/.local/bin`
3. Copy the scripts and the rc files: `cp *.sh zshrc bashrc ~/.local/lib/shell_functions/`, since `use_my_zsh` looks for `zshrc` next to itself
4. Make the scripts executable: `chmod 755 ~/.local/lib/shell_functions/*.sh`
5. Symlink each command into `~/.local/bin`:

   ```sh
   for f in ~/.local/lib/shell_functions/*.sh; do
       for name in $(sed -n -e '/^# COMMANDS:/{' -e 's/^# COMMANDS://p' -e 'q' -e '}' "$f" | grep . || basename "$f" .sh); do
           ln -sf "$f" ~/.local/bin/"$name"
       done
   done
   ```

   That uses the `COMMANDS:` names when a file has them, and the file name minus `.sh` when it doesn't.

6. Make sure `~/.local/bin` is on your `PATH`. A lot of distros already add it; check with `printf '%s\n' "$PATH"`. If it's missing, add this line to `~/.bashrc` or `~/.zshrc` (or whichever rc file your shell reads): `export PATH="$HOME/.local/bin:$PATH"`
7. Open a new terminal, or `source` the rc file you just edited.

Steps 2 through 5 are also what `bash funcupdate.sh -u` does, except it pulls the latest copy from GitHub instead of using your clone.

To update later, run `funcupdate -u`.

### Option B: every user on the machine

1. Clone the repo and step into it: `git clone https://github.com/NullAngst/shell_functions.git && cd shell_functions`
2. Make the directory: `sudo mkdir -p /usr/local/lib/shell_functions`
3. Copy the scripts and the rc files: `sudo cp *.sh zshrc bashrc /usr/local/lib/shell_functions/`
4. Make the scripts executable: `sudo chmod 755 /usr/local/lib/shell_functions/*.sh`
5. Symlink each command into `/usr/local/bin`, which is already on everyone's `PATH`:

   ```sh
   for f in /usr/local/lib/shell_functions/*.sh; do
       for name in $(sed -n -e '/^# COMMANDS:/{' -e 's/^# COMMANDS://p' -e 'q' -e '}' "$f" | grep . || basename "$f" .sh); do
           sudo ln -sf "$f" /usr/local/bin/"$name"
       done
   done
   ```

No `PATH` change needed for this one. Steps 2 through 5 are also what `sudo bash funcupdate.sh` does, pulling the latest copy from GitHub.

To update later, run `funcupdate`. It asks sudo for root itself, and so do `system_update`, `tmphost`, `ufw_tui` and `use_my_zsh`. Some distros (RHEL and its clones, for one) set sudo's `secure_path` without `/usr/local/bin`, so a plain shell's `sudo funcupdate` can't find the command and says `command not found`. The bundled bashrc and zshrc fix that: their `sudo` hands sudo the full path when the command is one of these scripts, and leaves everything else alone. Your `~/.bashrc` or `~/.zshrc` is a copy, so after an update copy the new one over it (`use_my_zsh` does that for zsh) to pick up changes like this.

If your installed copy is older than that and only says "Run it with sudo" or "this must be run as root", run funcupdate once by full path: `sudo /usr/local/bin/funcupdate`. After that, plain `funcupdate` works.

If you once did a per-user install (`funcupdate -u`) and later switched to this one, the old links in `~/.local/bin` come first on PATH and keep running the old copy. funcupdate warns about that after a system-wide update and prints the command that removes them.

### What funcupdate does

It clones the repo to a temp directory and copies the new set (plus `zshrc` and `bashrc`) into a staging folder next to the installed one. Then it removes every symlink in the `bin` directory that points into the `lib/shell_functions` directory along with the old scripts, moves the new ones into place and links them. That clean-out step is what keeps a renamed or removed script from leaving a dead command behind.

It's careful about what it touches:

- if the clone fails or comes back empty, or the new files don't fit on the disk, the current install is left exactly as it was
- symlinks it didn't create are left alone
- a command name that's already taken by a file it didn't create gets skipped with a warning, not overwritten

### Upgrading from the hyphenated layout

Older installs used `lib/shell-functions`. Updating moves you over on its own:

1. Run `funcupdate` (Option B) or `bash funcupdate.sh -u` from a fresh clone (Option A). On Option B, run it a second time this once: the first run still executes your old copy of funcupdate, the second runs the new one, which removes the old directory and its links.
2. Open a new terminal, so your shell forgets the old command paths.

The scripts move their own files the first time they run:

- `pw_manager` moves `~/.pw-manager-config` and `~/.pw-manager-vaults` into `~/.config/pw_manager/`
- `media_transcode` moves `~/.config/media-transcode/` and `~/.local/state/media-transcode/` to the underscore names, and the `.media-transcode/` folder in a scanned library to `.media_transcode/` on its next run there
- `ripcd` moves `~/.cache/simplecd-ripper/` to `~/.cache/ripcd/`

DON'T RUN AN OLD AND A NEW `media_transcode` ON THE SAME LIBRARY AT THE SAME TIME. Their lock folders have different names, so they can't see each other's locks and may grab the same file.

`system_update` and `funcupdate` now log to `/var/log/system_update.log`. The old `/var/log/system-update.log` is left where it is; delete it whenever you like.

### media_transcode 12 renamed its options

The old option names looked too much alike (`--min-size` filtered files, `--max-ratio` stopped encodes, `--scratch` and `--wip` were both "a folder for while it runs"). Version 12 renames them so each one says what it does, and every flag now matches its profile key: `--max-height` is `MAX_HEIGHT`, `--temp-dir` is `TEMP_DIR`.

The old flags and old profile keys still work. Each old flag prints a warning naming the new one, and a profile with old keys says so when it loads. To update a profile, load it and save it again: `media_transcode -p NAME --save-profile NAME -n -y`, or `s` in the settings screen.

| Old | New |
|---|---|
| `-d`, `--dir` / `SCAN_DIR` | `-i`, `--input-dir` / `INPUT_DIR` |
| `-m`, `--min-size` / `MIN_SIZE_GB` | `--larger-than` / `LARGER_THAN` |
| `-H`, `--height` | `--max-height` |
| `--10bit`, `--8bit` | `--bit-depth 10`, `--bit-depth 8` |
| `--audio copy` | `--lossless-audio keep` |
| `--audio compress --audio-codec C` / `AUDIO`, `AUDIO_CODEC` | `--lossless-audio C` / `LOSSLESS_AUDIO` |
| `--max-ratio` / `MAX_OUTPUT_PCT` | `--give-up-at` / `GIVE_UP_AT` |
| `--archive DIR` | `--archive-dir DIR` |
| `--delete`, `--keep` | `--originals delete`, `--originals keep` |
| `ORIGINALS="move"` | `ORIGINALS="archive"` |
| `-o`, `--output` | `-o`, `--output-dir` |
| `--suffix` | `--output-suffix` |
| `--scratch` / `SCRATCH_DIR` | `--temp-dir` / `TEMP_DIR` |
| `--wip` / `WIP_DIR` | `--in-progress-dir` / `IN_PROGRESS_DIR` |
| `--hw-decode` / `HW_DECODE` | `--gpu-decode` / `GPU_DECODE` |
| `HDR_MODE` | `HDR` |
| `-c`, `--config FILE` | `-p`, `--profile FILE` |
| `--set KEY=VALUE` | the key's own flag |

One default changed: originals are now kept unless you say otherwise. Before, the default was to move them to an archive dir that had no default, so a first run without a profile couldn't start. Saved profiles always have an `ORIGINALS` line, so this doesn't change what they do.

### media_transcode 11 converts HDR by default

Up to version 10, `media_transcode` skipped every HDR and BT.2020 file. From 11 on it converts them to SDR BT.709, and saved profiles without an `HDR` (or older `HDR_MODE`) line get that too. If a profile runs from cron with originals set to delete, that means your HDR originals get deleted after conversion. IF YOU WANT TO KEEP HDR MASTERS, ADD `HDR="skip"` TO THAT PROFILE OR SWITCH ORIGINALS TO ARCHIVE BEFORE THE NEXT RUN.

How it picks a backend: libplacebo first, since it tone maps on the GPU and is the only one that reads the Dolby Vision RPU. It gets a one-frame test at start, and if it can't get a Vulkan device the run says why and uses zscale on the CPU. zscale does HDR10, HLG and Dolby Vision files that carry an HDR10 or HLG base layer (profiles 7, 8.1, 8.4). Dolby Vision without one (profile 5, common on streaming-service rips) is skipped and logged when only zscale works, because it comes out green and purple without the RPU.

`--tonemap-curve auto` uses bt.2390 on libplacebo and mobius on zscale, which keep normal white at about 85 to 90% brightness. Before version 12, auto meant libplacebo's own default curve (about 66% in testing) or hable on zscale (about 75%), so converted files looked dim. If you liked the old look, set `--tonemap-curve hable`.

Tone mapping to 8-bit is dithered, but `--bit-depth 10` still gives smoother gradients in skies and dark scenes. I'd use it for converted HDR files.

## Where things end up

| Command | Paths it writes |
|---|---|
| `media_transcode` | Profiles in `~/.config/media_transcode/` (respects `$XDG_CONFIG_HOME`), run logs in `~/.local/state/media_transcode/` (respects `$XDG_STATE_HOME`), and inside the scanned directory: `_HDR_files_to_check.log` and a `.media_transcode/` folder holding per-file locks and the no-gain list. |
| `media_transcode_podman` | Profiles in `~/.config/media_transcode_podman/` (on first run, your `media_transcode` profiles are copied there), run logs in `~/.local/state/media_transcode_podman/`, and the same `_HDR_files_to_check.log` and `.media_transcode/` folder in the scanned directory as `media_transcode`. The lock folder is shared on purpose, so both can work on one library. |
| `pw_manager` | Settings and the known-vaults list in `~/.config/pw_manager/` (respects `$XDG_CONFIG_HOME`), open vaults in `/dev/shm` (or `$XDG_RUNTIME_DIR`), backups in a `backups/` folder next to each vault. |
| `ripcd` | Output defaults to `~/Music` (it asks), resume checkpoints in `~/.cache/ripcd/` (respects `$XDG_CACHE_HOME`), removed once a disc rips cleanly. |
| `use_my_zsh` | `~/.zshrc` and `/root/.zshrc` (the old ones kept as `.zshrc.bak-<date>`), `/etc/shells`, and with `-n` the useradd defaults. |
| `tmphost` | `/etc/hosts`, in lines that end in `# tmphost`. With `-b`, only a browser profile in `/tmp` (respects `$TMPDIR`), deleted when the window closes. |
| `system_update`, `funcupdate` | `/var/log/system_update.log`, only with `-l` / `--log`. |
| `funcupdate -u` | `~/.local/state/shell_functions/funcupdate.log`, only with `-l` / `--log`. |
| `AppImageContain` | The container list in `~/.config/appimage_contain/containers/` (respects `$XDG_CONFIG_HOME`), menu entries as `~/.local/share/applications/appimage_contain_NAME.desktop` (respects `$XDG_DATA_HOME`), and in each container folder a `.appimage_contain/` holding the unpacked app, its icon and its machine-id. Whatever the app itself writes stays in its folder. |

Everything else writes only where you point it.

Note that `media_transcode`, `media_transcode_podman`, `pw_manager` and `ripcd` use the home directory of whoever runs them. Run them with `sudo` and they read and write under `/root`, not under your home.

## Uninstalling

Option A: `find ~/.local/bin -maxdepth 1 -type l -lname "$HOME/.local/lib/shell_functions/*" -delete && rm -rf ~/.local/lib/shell_functions`

Option B: `sudo find /usr/local/bin -maxdepth 1 -type l -lname '/usr/local/lib/shell_functions/*' -delete && sudo rm -rf /usr/local/lib/shell_functions`

Both only remove symlinks that point into the install directory, so nothing else in your `bin` gets caught.

## Packing and unpacking with pack and unpack

```
pack ~/Projects/docs
unpack docs.tar.zpaq
```

`pack` alone opens a screen with every setting on it. Type a number to change one, and press Enter to start. Nothing gets packed before that.

```
 What to pack
   1  Files, folders    /home/you/Projects/docs (212 files, 1.3 GiB)
 How to pack it
   2  Compression       smallest (zpaq), about 310.2 MiB, about 20 min
   3  Threads           every core there's RAM for (8)
   4  Encrypt           no
   5  Split             no
 Checksums
   6  Of the files      yes, inside the archive
   7  Of the archive    yes, in a .sha256 file next to it
 Where things go
   8  Archive           next to the original
   9  Original          ask once the archive is checked
 Other
  10  Tool output       hidden, unless something fails
```

1 takes as many files and folders as you like. Tab completes names, and you can drop files onto the terminal. Options fill the screen in, so `pack -f -o /mnt/usb` opens it with those two set.

With a file or folder, like `pack ~/Projects/docs`, it skips the screen and only asks about what you didn't set with an option. Both ways show an estimated size and time for the two kinds of compression:

- **Smallest** is `zpaq -m5`. On a mixed 212 MB test set it came out 17% smaller than `xz -9e`. It's slow, and just as slow to unpack, so a big folder can take hours.
- **Fast** runs `xz -9e` and `bzip3` at the same time and keeps the smaller one. bzip3 tends to win on text, xz on programs.

Neither does much for video, JPEGs or files that are already zipped.

What it does to keep your files safe:

- The finished archive is unpacked again and compared before it asks about deleting. With zpaq that takes as long as the packing did.
- Right before deleting, it looks at the original once more, and keeps it if anything was added, removed or changed in the meantime.
- It never writes over anything. If `docs.tar.zpaq` is taken, you get `docs_1.tar.zpaq`.

Things to know:

- It needs free space next to the archive while it works, up to twice the size of the original, or three times with `-e` or `-s`.
- Permissions, dates, symlinks, hard links and empty folders are kept. Owners are too, but only root can set them when unpacking. ACLs and extended attributes are not kept. BusyBox's `tar` doesn't set the dates of folders and symlinks when it unpacks.
- zpaq takes about 850 MB of RAM per thread, for unpacking as well.
- With `-e`, A LOST PASSWORD MEANS A LOST ARCHIVE. The file name stays readable. An unencrypted copy is on the disk while it works, and it's deleted afterward, not shredded.
- In a script, set every answer with a flag, or use `-y`. Without a terminal to ask on, it stops and says what's missing. `pack -h` lists them all.

`unpack` checks the checksums `pack` made, the one next to the archive before opening it and the ones inside right after. If something doesn't match, it names the files and keeps the archive. Then it opens any archives it finds inside, as it always has, and deletes those. If you want to run `sha256sum -c docs.sha256` by hand later, use `unpack -k`, which keeps them.

It opens `.gpg` files only when they have the names `pack` gives them and you name them yourself. `pw_manager` vaults and `folder_encrypt` files are left alone.

To open an archive without `unpack`: `zpaq x docs.tar.zpaq -to out`, then `tar -xpf out/docs.tar`. Parts join with `cat docs.tar.zpaq.* > docs.tar.zpaq`, once the `.sha256` is out of the way.

## Sandboxing AppImages with AppImageContain

`AppImageContain` runs an AppImage in a bubblewrap sandbox that sees one folder of yours and nothing else. An AppImage normally runs as you, with your whole home folder open to it. I use this for games from people I don't know, since auditing every release isn't realistic.

### Prerequisites

- `bwrap` (bubblewrap). Flatpak already pulls it in on most desktops.
- `unsquashfs`, so the AppImage can be unpacked without running anything from it. It works without it (see "How it unpacks"), but install it.
- `xdg-dbus-proxy`, only for containers with `dbus=on`. Flatpak installs it too.
- User namespaces enabled in the kernel, which they are on every mainstream distro.

I'm on Tumbleweed, so in my case `sudo zypper install bubblewrap squashfs`. On Debian and Ubuntu it's `bubblewrap squashfs-tools`, it depends on your system.

### Using it

1. Make a container: `AppImageContain RE-Amped2-v0.6.4-Linux-x64.appimage ~/Games/Re-Amped2 -p gaming`. The folder becomes the app's home, and the container is named after it (`-n` picks another name).
2. Put anything the app needs into that folder, a disc image, mods, whatever, since it can't see anywhere else. Or share it instead of copying it: `-S ~/ISOs` when making the container, or `-e Re-Amped2 share+=~/ISOs` later.
3. Run `AppImageContain` for the menu, or `AppImageContain -r Re-Amped2` to start it directly.
4. Options for the app itself go after `--`: `AppImageContain -r Re-Amped2 -- --install "Amped 2.iso"`. Paths in them are as the app sees them, so a file in the container folder is just `~/name`. Options it needs every time go in its settings with `arg+=`, see below.

`-m` when making one (or menu entry on in the edit menu) adds it to your applications menu, so it launches like anything else.

The menu, `AppImageContain` with nothing after it:

- a number runs that container, and you come back to the menu when it closes
- `a` adds one, asking for the file, the folder, the profile, network, D-Bus, one shared folder and a menu entry
- `e2` edits container 2: flip the profile, network, X11, D-Bus or menu entry, add and remove shared folders, environment variables and app arguments, swap in a new AppImage, or open a shell inside it
- `d2` removes container 2
- `q` quits

### Profiles and settings

`app` (the default, or `-a`) gets the screen, sound and GPU. `gaming` (`-p gaming` or `-g`) adds controllers: `/dev/input`, the `hidraw` nodes and udev's device list, which SDL needs to find pads, gyro and rumble.

Change a container without the menu with `-e NAME KEY=VALUE...`, and `-e NAME` alone shows its settings:

| Setting | Values | What it does |
|---|---|---|
| `profile` | `app`, `gaming` | Controllers or not |
| `net` | `on`, `off` | Off gives it a network of its own with nothing in it but loopback: no internet, no LAN, nothing listening on your machine's localhost |
| `x11` | `on`, `off` | Off means Wayland only |
| `dbus` | `on`, `off` | On lets it keep the screen awake and send notifications, and nothing else on D-Bus. See below |
| `menu` | `on`, `off` | The applications menu entry |
| `share+=PATH` | a folder or file, `:rw` on the end to allow writing | Shows it one more folder or file, read-only unless `:rw`. `share-=PATH` takes one off, `share=` clears them all |
| `env+=KEY=VALUE` | any variable | Set every time it starts, over the defaults. `env-=KEY` takes one off, `env=` clears them all |
| `arg+=ARG` | one argument | Passed to the app every time, before anything typed after `--`. `arg-=ARG` takes one off, `arg=` clears them all |

For example:

- `AppImageContain -e Re-Amped2 net=off` once a game no longer needs to download anything
- `AppImageContain -e Re-Amped2 share+=~/ISOs` to show it your disc images, read-only, without copying them
- `AppImageContain -e Re-Amped2 env+=SDL_VIDEODRIVER=wayland x11=off` to run an SDL2 game on Wayland and close X11 for it
- `AppImageContain -e SomeElectronApp arg+=--no-sandbox` for an Electron app that won't start otherwise
- `AppImageContain -e Re-Amped2 dbus=on` if the screen dims or locks while you play with only a controller

Several go in one line, like the third example. Use one `arg+=` per argument, so an argument with spaces stays one argument.

A shared folder shows up at the same path as on your machine, so `~/ISOs/game.iso` is the same file inside and out. One inside your home leaves an empty folder (or for a file, an empty file) of that name in the container's folder, since that's where it gets mounted. A share that isn't there when the app starts, like a drive that isn't plugged in, is skipped with a warning. You can't share your whole home folder or anything above it; that would defeat the point.

The settings live in `~/.config/appimage_contain/containers/NAME.conf`, plain text. If you move a container's folder, fix its `dir=` line there.

`AppImageContain -u NAME new.AppImage` swaps in a new version and leaves everything else in the folder alone, saves included. `-d NAME` takes it off the list and out of the menu, then asks whether to delete the folder too. Say no and the folder stays exactly as it was.

### What the sandbox gets and doesn't

It gets:

- its folder, as its home, read and write, plus the unpacked AppImage at `/opt/app`. The `.appimage_contain` folder in there is read-only for it, so it can't tamper with what gets mounted on the next run
- `/usr`, `/etc` and `/sys` read-only, so system libraries, fonts and GPU drivers work
- `/dev/dri` (and the NVIDIA device nodes when there are any)
- the Wayland socket, the X11 socket unless `x11=off`, and the PipeWire and PulseAudio sockets
- the network unless `net=off`
- anything you shared with `share+=`, read-only unless you said `:rw`
- with `gaming`: `/dev/input`, `/dev/hidraw*` and `/run/udev`. `/dev/input` only hands over what your user can already open, which is gamepads, not keyboards.
- with `dbus=on`: a filtered session bus that only reaches `org.freedesktop.ScreenSaver` and `org.freedesktop.Notifications`

It doesn't get:

- the rest of your home folder, other drives, `/mnt`, `/media`, or network mounts
- the real D-Bus. So no tray icons, file picker portals, Discord rich presence, GameMode or KWallet, and without `dbus=on` no notifications or screen-awake either. The session bus lets a program ask systemd to start commands outside any sandbox, so it stays out.
- your environment. It's cleared, and only locale, terminal, display and `SDL_*` variables are passed in, plus whatever you set with `env+=`, so tokens and the SSH agent don't leak in.
- your machine-id. Each container gets a random one of its own.
- a temp folder that lasts. `/tmp` is in RAM and empty on every launch.

### Things to know

DON'T POINT IT AT A FOLDER YOU CARE ABOUT. The app can read, change and delete everything in its folder, and `-d` with a yes deletes the whole thing. Give each app a fresh folder.

- This is namespaces, not a virtual machine. The kernel is shared, so a kernel exploit gets out. It stops an app from casually reading your files, which is the common case.
- Either sound socket also lets the app record from your microphone.
- Any X11 client can read the keystrokes and screen of other X11 windows. On a Wayland desktop that means other XWayland apps. If the app runs on Wayland, turn X11 off. SDL2 games use X11 by default; `env+=SDL_VIDEODRIVER=wayland` makes them try Wayland, then `x11=off` once it works.
- With the network on, the app can also reach services on your machine's localhost and Unix sockets in the abstract namespace. `net=off` closes both.
- Electron apps may refuse to start because Chromium's own sandbox can't nest inside this one. If so, give them `arg+=--no-sandbox`. Bubblewrap is the sandbox at that point.
- A read-write share is as exposed as the container's own folder. The app can change or delete anything in it.
- How `dbus=on` works: `xdg-dbus-proxy`, the same filter Flatpak uses, runs outside the sandbox and passes on only calls to the two services above. Everything else on your session bus is invisible to the app. The proxy stops when the app does. SDL games running under X11 ask through D-Bus, so they need this. Under Wayland, SDL asks the compositor directly.
- AppImages that update themselves can't, since they can't see their own file. Use `-u`.
- `hidraw` nodes are picked up at launch. Plug a DualShock or DualSense in before starting the game if you want gyro or the touchpad. Plain gamepad input hotplugs fine.
- `-s NAME` opens a shell inside the sandbox with the same view as the app, for checking what it can see.

### How it unpacks

An AppImage is a small ELF runtime with a squashfs image glued on the end. `AppImageContain` reads the runtime's ELF header to find where the image starts and hands that offset to `unsquashfs`, so nothing from the AppImage runs on your machine while unpacking. `unsquashfs` itself runs in a sandbox that sees only the AppImage and the folder it unpacks into, since a crafted image could write outside that folder in versions before 4.5.1.

Without `unsquashfs`, or for an AppImage that isn't squashfs inside (some newer ones use DwarFS), it falls back to the AppImage's own `--appimage-extract`, run inside a sandbox that sees a scratch folder and has no network. Older AppImages need `libfuse2` installed even for that, which is one more reason to have `unsquashfs`.

The icon for the menu entry is also copied from inside a sandbox that only sees the app's folder, so an icon symlinked to one of your files copies nothing.

### Tests

`bash tests/appimage_contain_test.sh` tests it without touching your real home folder or container list. The first half checks the ELF reading, names, settings, the folder-safety check and the settings file. The second half builds a fake AppImage and runs it in real sandboxes, then checks what it could see: the rest of your home, shares, environment, network, machine-id and D-Bus. That half needs `bwrap`, `mksquashfs` and `unsquashfs` (and `dbus-daemon`, `dbus-send` and `xdg-dbus-proxy` for the D-Bus part), and skips itself without them. GitHub Actions runs shellcheck on every script and runs these tests on every push to main and every pull request, along with everything else in `tests/`. See [maintenance.md](maintenance.md) for what each one covers.

## Seeing a site on another server with tmphost

`tmphost` sends one domain to an IP you pick, on your machine only. I use it to look at a site on its new server before the DNS gets switched.

1. Run `tmphost domain.tld 203.0.113.10`. Both `domain.tld` and `www.domain.tld` now go to that IP, for every program on the machine.
2. Open the site in a private window, since a normal one may still hold a connection to the old server or a cached redirect.
3. Press Enter back in the terminal, and the entry is gone. Ctrl+C or closing the terminal does the same.

You can give it either name, or paste a whole URL. It works out the domain and always maps both.

`tmphost -b domain.tld 203.0.113.10` skips the hosts file and sudo. It opens a browser window with a profile of its own, where only those two names go to that IP. It starts with an empty cache and leaves nothing behind when you close it, so it's the one I'd use when all you need is a look at the site. It takes the first Chromium-based browser it finds (Brave, Chromium, Chrome, Vivaldi, Edge). To pick one, set `TMPHOST_BROWSER` in your rc file, to a command, a path to an AppImage, or something like `flatpak run com.brave.Browser`. Firefox can't do this, it has no option for it.

`tmphost -k domain.tld 203.0.113.10` adds the entry and gives you the prompt back. IT STAYS THERE, REBOOTS INCLUDED, UNTIL YOU RUN `tmphost -c`. That also cleans up after a power cut or a `kill -9`, the two things the normal mode can't undo after.

Things to know:

- A certificate warning is normal when the new server doesn't have a certificate for the domain yet. If the domain uses HSTS, your normal browser won't let you past it. The `-b` window usually will, since it has never seen the site before.
- The bar about an unsupported command-line flag in the `-b` window is normal. The flag it names is the mapping.
- To check that you're on the right server, open the browser's dev tools, Network tab, click the first request and look at Remote Address.
- Other subdomains aren't included. For `shop.domain.tld`, run it again in another terminal.
- If the hosts file already has the domain, it stops and shows you the line, since two entries for one name would fight.
- A browser set to use a proxy usually ignores both ways, because the proxy looks up the name.

## Included shell config (`zshrc` / `bashrc`)

The repo also ships a `zshrc` and a `bashrc`: my prompt, history settings, completion, and a git-aware prompt. They're optional and the commands work fine without them.

The prompt colors come from my kitty themes in [NullAngst/kitty-themes](https://github.com/NullAngst/kitty-themes), so the prompt matches whichever one kitty is running. Kawaii Dark is the default. The others are `kawaii-light`, `amber`, `blurple`, `modern-dark`, `modern-light` and `verdigris-copper`. To switch, set `ZSH_PROMPT_THEME=amber` (zsh) or `BASH_PROMPT_THEME=amber` (bash) before the rc file runs, in `~/.zshenv` say, or edit the default line near the top of the file.

The prompt color tells you where you are: red as root, blue in a git repo, green in a Python project, the theme's accent color everywhere else. The arrow on the second line turns red when the last command failed.

The bash prompt hook goes in front of whatever `PROMPT_COMMAND` already holds instead of replacing it, so terminal integrations that use it keep working.

Both define three aliases, which `funchelp` also lists. Each one is only set if the tool underneath supports it, so a machine without rsync still has a working `cp`.

- `ls` runs `ls --color=auto -Flartchs`
- `grep` runs `grep --color=auto -i -n -I`, so it is always case-insensitive
- `cp` runs `rsync -vpartlXEHhP --ignore-existing`

Watch the `cp` alias. `--ignore-existing` silently skips any file that already exists at the destination instead of overwriting it, and rsync's trailing-slash rules for directories differ from `cp`'s. Aliases only apply in interactive shells, so scripts still get the real `cp`, but it will catch you out at the prompt at some point. Delete the line if you'd rather keep the real `cp`. The same goes for `grep` if you don't want case-insensitive by default.

Both add `~/.local/bin` to `PATH`, so they cover step 6 of Option A.

### Setting it up with use_my_zsh

`use_my_zsh` does the whole zsh switch in one go. It checks that zsh is installed and actually runs before changing anything, offers to install it with your package manager if it isn't (apt, dnf, yum, zypper, pacman, apk, xbps, emerge, or eopkg), adds it to `/etc/shells` if it's missing there, installs the `zshrc` for you and for root with your old one backed up, and sets zsh as the login shell for both.

1. Run it from your own account: `use_my_zsh`. It asks sudo for root and figures out "you" from that
2. Log out and back in, or just run `zsh`.

Options:

- `-t amber` makes a different theme the default in the installed file
- `-u name` sets up a different user than the one running sudo
- `-R` leaves root's shell and zshrc alone
- `-n` also makes zsh the default shell for accounts created later
- `-k` also installs my kitty themes for you, with the same theme active (needs `git`)
- `-y` installs zsh without asking

It uses the `zshrc` sitting next to it when there is one (the install steps above put it there), and downloads it from this repo otherwise. Either way it checks that the file really is this repo's zshrc and passes `zsh -n` before installing it.

IF YOUR ACCOUNT COMES FROM LDAP, SSSD OR SIMILAR, THE SHELL CHANGE WON'T STICK LOCALLY. The script tells you when that happens; change the shell wherever the account lives.

Now every command is on your `PATH`, runs the same from Bash or Zsh, `funchelp` lists them whenever you forget one, and your prompt matches your terminal. Tinker as you see fit.

## More

- [CHANGELOG.md](CHANGELOG.md): what changed in each update, and why
- [maintenance.md](maintenance.md): what to check every couple of months

## License

AGPL-3.0. The full text is in [LICENSE](LICENSE).
