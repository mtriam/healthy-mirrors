# healthy-mirrors

Checks mirror health and automatically keeps only healthy mirrors active, so that upgrades fail less often and `pacman` does not waste time on mirrors that are out of sync or dead.

## Quick start

Install `hm` and enable automatic mirror checks:

```bash
git clone https://github.com/mtriam/healthy-mirrors.git && \
cd healthy-mirrors && makepkg -si && sudo hm-setup --defaults
```

That's it! `makepkg -si` builds and installs the package and `hm-setup --defaults` enables and starts `hm-daemon` with the default settings (no questions asked). The daemon automatically checks mirror health before matching package-management operations. It disables unhealthy or out-of-sync mirrors by commenting them out with a `#UH#` marker, so that `pacman` does not run into them during an upgrade. The build needs `git` and `base-devel`. To choose the daemon options yourself, run `sudo hm-setup` without `--defaults` (see [hm-setup](#hm-setup)).

No aliases or wrappers are needed.

**By default the daemon only checks and warns** (`DENY_ON=off`): if `hm` cannot bring the lists up to date (no healthy mirror, a skipped list, an API that is down), you get a warning in the journal and a desktop notification, and the program that triggered the check continues with the existing lists. A blocking mode (`DENY_ON=mirrors-partial` or stricter) makes the daemon refuse to start `pacman -Syu`, `yay`, ... on lists that `hm` knows to be bad; **starting a blocked program again within 60 seconds lets it through.** See [Blocking mode](#blocking-mode-deny_on) to turn it on.

Example output of hm:  
![Example output of hm](docs/output.png)

See [Usage](#usage) for manual operation, [hm-daemon](#hm-daemon) for details and configuration, [Blocking mode](#blocking-mode-deny_on) for making sure nothing runs with outdated lists, and [Limitations](#limitations) for what `hm` deliberately does not do.

## What it is for, and what it is not

An out-of-sync mirror does not normally damage a system by itself. `pacman` asks for every package by the exact file name listed in its databases, so a mirror that is behind answers with an error (404) and `pacman` tries the next mirror; if no server can provide a file, the upgrade stops with an error, before anything is installed. What `hm` is for is avoiding exactly that nuisance: failed or slow upgrades, repeated failovers, and databases and packages that come from mirrors in different states. It keeps only the mirrors that the status APIs report as healthy active, right before the upgrade.

It is not a protection against:

- **Inconsistent repositories at the source.** If the repositories themselves are briefly inconsistent (for example a new kernel is published before the matching out-of-tree module, such as `nvidia`), every mirror has the same problem, healthy or not. Read what an upgrade is going to do before you confirm it.
- **Partial upgrades caused by the user,** such as `pacman -Sy` followed by installing a package, `IgnorePkg`/`IgnoreGroup`, `--overwrite` or `-dd`.
- **Packaging errors.** `pacman` only checks the dependencies that packages declare; a package that needs a certain version of another one without saying so is not caught, by `hm` either.
- **Differences between repositories on CachyOS.** `hm` judges every mirrorlist on its own. It does not compare the CachyOS repositories with the Arch Linux ones, so a CachyOS package that is ahead of or behind the Arch Linux repositories, or one that falls back from an optimized repository to the plain Arch Linux one, is not detected.
- **Packages from outside the repositories** (for example the AUR) that have to be rebuilt after a library changes.
- **Interrupted transactions** (power loss, a failed hook). They have nothing to do with the mirrorlist.

Ranking mirrors by speed (for example with `reflector` or `rate-mirrors`) is a separate task that `hm` does not do.

## What it does

The `hm` script reads existing mirror-list files included via `/etc/pacman.conf` (including ordinary shell-glob patterns) and checks the current CachyOS and Arch Linux mirror status using their respective APIs. Non-absolute or missing `Include` entries are skipped; if no existing mirror-list file is found, the script fails. A mirror-list file that is a symlink is an error (see [Limitations](#limitations)).

### Data sources and the CachyOS fallback

| Data | Address |
|---|---|
| CachyOS (primary) | `https://cachyos.org/archlinuxmirrorlist/api/cachyos-mirrors` |
| CachyOS (fallback) | `https://dashboard.cachyos.org/api/v1/mirrors` |
| Arch Linux | `https://archlinux.org/mirrors/status/json/` |

`hm` reads the CachyOS mirror status from the primary address, the one `rate-mirrors cachyos` uses by default, which was chosen for its response time (`test-hm-api.sh` measures both addresses). It switches to the fallback, the CachyOS dashboard API, only if the primary one cannot be used: the download fails, the response is not valid mirror data, or more than half of its entries are malformed. Both addresses are expected to serve the same data; the format is the same and the content was identical when compared (see [`test-hm-api.sh`](#api-fallback-and-api-comparison-test-hm-apish)).

When the fallback is used, `hm` says so on stderr, with the reason, and carries on with the data it got. This is not an error: the exit status is not changed, no desktop notification is sent, and `hm-daemon` does not block anything because of it.

```text
hm: warning: CachyOS API https://cachyos.org/archlinuxmirrorlist/api/cachyos-mirrors is not usable (download failed: curl: (22) The requested URL returned error: 503); using the fallback https://dashboard.cachyos.org/api/v1/mirrors
```

**The CachyOS and Arch Linux APIs are independent of each other.** If both CachyOS addresses fail, `hm` still checks and updates the Arch Linux lists, and the other way round. The lists of the failed API are left exactly as they are (summary: `arch (29/7, ERR)`), `hm` names the API and the reason in a warning and, outside a terminal, in a desktop notification, and exits with status `3`. Only if no list can be checked at all (every needed API failed) is nothing changed. An API that no managed list uses (for example CachyOS on a pure Arch system) is not downloaded at all, so its outage does not matter. The Arch Linux API has no fallback.

```text
==== mirror summary (on/off): cachyos-v4 (21/7) | cachyos (20/8) | arch (29/7, ERR) ====
WARNING: mirror status unavailable: Arch Linux: download failed: curl: (28) Connection timed out
hm: left unchanged: arch
```

Every download is limited to 10 seconds, so on a very slow network one `hm` run can take up to about 30 seconds (primary, fallback and Arch Linux API). The default `HM_TIMEOUT` of `hm-daemon` (45 s) stays above that.

### Health rules

For CachyOS, `hm` judges every mirrorlist by the repositories that `pacman.conf` really takes from it. It reads the `[section]` names of the `Include` lines (for example `[cachyos-v4]`, `[cachyos-core-v4]` and `[cachyos-extra-v4]` for `cachyos-v4-mirrorlist`; the Zen 4 and Zen 5 repositories `[cachyos-znver4]`, `[cachyos-core-znver4]` and `[cachyos-extra-znver4]` use the same `cachyos-v4-mirrorlist`) and matches them with the repository names in the API (the check path `x86_64_v4/cachyos-znver4` belongs to the repository `cachyos-znver4`). A mirror is considered healthy for a list only if **all reported checks of those repositories are synchronized**: repositories you do not use do not matter, and if you enable several sets (for example `v4` and `znver4`), all of them must be synchronized. If none of the section names matches a repository of the API, `hm` falls back to the whole architecture chosen by the file name of the list: a name containing `v3` uses the `x86_64_v3/` checks, a name containing `v4` the `x86_64_v4/` checks, and any other CachyOS list the `x86_64/` checks.

For Arch Linux mirrors, it keeps only active HTTPS mirrors **that are fully synchronized (`completion_pct = 1.0`), have a reported synchronization time, and have a delay of less than one hour**.

The Arch Linux status data comes from a periodic check by archlinux.org (its `last_check` field) and can be minutes old; `hm` trusts it as it is. If it is older than `HM_MAX_SNAPSHOT_AGE` seconds (default `3600`, `0` turns it off), `hm` prints a warning on stderr (in the journal when the daemon runs it). Nothing else changes: no exit status, no notification, no different decision.

The script updates the mirrorlist files by commenting out unhealthy mirrors with a `#UH#` marker while leaving healthy mirrors active. Mirrors that the API knows are re-evaluated on each run, so their status is refreshed. A marked mirror that the API no longer lists keeps its marker. Use `hm --clean` to remove the markers.

Only mirrors that the APIs know are ever disabled: a mirror is commented out when the API lists it and reports it as unhealthy. Mirrors the APIs do not list at all (a local cache, your own server, a company mirror, ...) are left exactly as they are and count as active in the summary. For example, on CachyOS the `cachyos-rate-mirrors` tool typically puts `https://archlinux.cachyos.org/repo/$repo/os/$arch` at the top of `/etc/pacman.d/mirrorlist`; the Arch mirror status API does not list it, so `hm` keeps it and the Arch list is summarized as `, 1 other`. `hm` cannot judge such mirrors: if one of them is unreachable from your location, remove it from the list yourself. Side effect: a mirror that has been removed from the API, or a variant of a mirror (for example `http://`) that the API does not list, also stays active, unless an earlier run has already disabled it: then it stays disabled until the API lists it again or you run `hm --clean`.

**Every list is judged on its own.** A list that cannot be updated safely is left exactly as it is, and the other lists are updated as usual. A list is skipped when it would end up without an active mirror, or when it contains mirrors the API knows but none of them is healthy (unmanaged mirrors alone are no replacement for the official ones; this usually means that the API data for that list is wrong or incomplete). A list whose API is unavailable is left unchanged as well (marked `ERR`, see above). `hm` reports the skipped lists in one warning and, outside a terminal, in one desktop notification:

```text
==== mirror summary (on/off): cachyos-v4 (21/7, skipped) | cachyos (20/8) | arch (29/7, 1 other) ====
WARNING: left unchanged: cachyos-v4: none of the mirrors listed by the API is healthy (no active mirror would be left)
```

A skipped list is shown with the state it currently has (marked `skipped`). The exit status tells the outcome apart (see [Exit status](#exit-status)): if only some lists are skipped, `hm` exits with status `2`; if no list could be updated although the API works, with status `1`.

API responses and mirror URLs are validated, and API data is never interpreted as `sed` or regex syntax. Entries of an API response that cannot be used are skipped with a warning (`ignored N of M malformed entries`); a response in which more than half of the entries are malformed is refused (for CachyOS this is one of the reasons to switch to the fallback).

Updates are transactional: every changed file is first staged and backed up next to the original (`.hm-stage.*`, `.hm-backup.*` in the mirrorlist directory), checked against an invariant (the only difference may be the `#UH#` marker in front of `Server` lines), and then replaced with `mv`. A file that was changed after `hm` read it (for example while `sudo` was asking for the password) is not overwritten: the run fails and can simply be repeated. If any step fails, files already replaced are restored from their backups, so a failed run leaves the mirrorlists as they were. `SIGTERM`, `SIGINT` and `SIGHUP` received during an update are deferred until it has finished. Each individual file is replaced atomically, but a set of files cannot be replaced as one atomic operation (see [Limitations](#limitations)). If `hm` is killed with `SIGKILL` in the middle of an update (for example by the daemon timeout), leftover `.hm-stage.*` / `.hm-backup.*` files may remain. `hm` removes `.hm-stage.*` files older than one day (as root on every run, as a regular user whenever it writes anyway); `.hm-backup.*` files are never removed automatically, because after a failed rollback a backup may be the only intact copy. A successfully restored file consumes its backup, so only backups of files that could not be restored are kept, and they are reported.

After processing the mirror lists, it prints a summary showing the number of active and disabled mirrors for each list (`on/off`); when mirrors unknown to the APIs were left untouched, their number is added as `, N other` (they are included in `on`), a list that was left unchanged is marked `, skipped`, and a list whose API was unavailable is marked `, ERR`.

Which API a list uses is decided by its file name: a name containing `cachyos` uses the CachyOS API, `mirrorlist` (or `arch-mirrorlist`) uses the Arch Linux API. Any other list (for example `chaotic-mirrorlist`) has no mirror status API: `hm` never changes it, not even old `#UH#` markers (use `hm --clean` to remove them), and the summary shows only its number of active mirrors, e.g. `chaotic (6)`. Such a list is never `ERR`, and an outage of an API does not affect it. If a run has only such lists, `hm` changes nothing and exits with status `0`.

### Exit status

| Status | Meaning |
|---|---|
| `0` | All lists were processed: healthy mirrors are active, unhealthy ones are disabled. This includes a run that used the fallback CachyOS API. |
| `1` | An error (for example a symlinked mirrorlist or a failed update), or no list could be updated although the API works (no healthy mirror). Nothing was changed. |
| `2` | Some lists were skipped (left exactly as they were, possibly out of date), the others were updated. Takes precedence over `3`: if an API was unavailable at the same time, that is reported too, but the status stays `2`. |
| `3` | The mirror status could not be obtained for at least one API (CachyOS, i.e. both addresses, or Arch Linux): it is unreachable, returns unusable data, or the data cannot be parsed. The lists of that API were left unchanged, and the lists of the other API were still checked and updated. If no list could be checked at all, nothing was changed. |

Status `2` also applies to `--dry-run`, so that a preview agrees with a real run. A caller that must not continue with lists that are not up to date (the `up` function below, [hm-daemon in a strict blocking mode](#blocking-mode-deny_on)) should treat everything other than `0` as "not safe".

## Limitations

- **Symlinked mirrorlists are not supported.** `hm` stops with an error. Updating a symlink would write through it, outside of the transaction (copying a symlink over the staging file with `cp -a` turns the staging file itself into a symlink).
- **`Include` paths containing whitespace are not supported.** They are split into words and not recognized. `hm-setup` refuses them as well.
- **A skipped or unavailable list keeps its previous state.** That state may contain `#UH#` markers from an earlier run, which can be out of date until the API data for that list is healthy again (or the API is reachable again).
- **Repositories are matched by the names of the `pacman.conf` sections.** A renamed section is not recognized; if none of the sections that include a list matches the API, `hm` judges the list by the whole architecture (see [Health rules](#health-rules)).
- **A set of files is not replaced atomically.** Every file is replaced atomically (and each one is valid on its own), but a program that reads the mirrorlists while `hm` runs may briefly see some lists updated and others not. When `hm` is started by `hm-daemon`, such programs are held until it finishes. After a crash or power loss, every file is either the old or the new version, and leftover `.hm-stage.*` / `.hm-backup.*` files may remain.
- **No locking between runs.** Two `hm` runs at the same time (for example a manual `hm` while the daemon runs one) are not serialized. The result is one of the valid states, possibly built from two different API snapshots; the next run corrects it.
- **Unmanaged mirrors are never judged** (see above), and a failed run keeps the lists as they were: they may be out of date, never half-written.
- **Lists without an API are not managed.** A mirrorlist that is neither a CachyOS list nor the Arch Linux list (for example `chaotic-mirrorlist`) is left exactly as it is on every run; it only appears in the summary with its number of active mirrors.
- **The CachyOS fallback is a second address, not an independent source.** Both addresses are served by CachyOS and may share the same backend, so the fallback protects against one address being down or broken, not against wrong data. The Arch Linux API has no fallback.
- **An API outage blocks only in the strict modes `failure` and `partial`** (never with the default `DENY_ON=off`), even when the other API's lists were updated. In the other modes the programs continue; the lists of the unavailable API keep the state of the last successful run.
- **Abbreviated long options** of `pacman` (such as `--syn`) are not recognized by `hm-daemon`.
- **Blocking mode is a guard, not a security boundary.** See [Blocking mode](#blocking-mode-deny_on): it can be bypassed on purpose (retry within the cooldown), and it does not apply to requests beyond `MAX_HELD`, to programs that are not recognized as clients, or while the daemon is not running.

## Requirements

All dependencies are already satisfied on a default CachyOS installation.

`hm`:

- `bash`, `curl`, `jq`, `sed`, `grep`, `awk`, `cmp`, `find`, `mktemp`, `mv`, `cp`, `timeout`
- `sudo` (only when mirrorlist files need to be updated and you are not root)

`hm-daemon` (optional):

- `systemd`
- `python3`
- a kernel with fanotify permission events (`CONFIG_FANOTIFY_ACCESS_PERMISSIONS`)

Desktop notifications on errors (optional): `notify-send` (`libnotify`), `setpriv` and `loginctl` (`util-linux`, `systemd`), and a running notification daemon in your session.

`hm-setup` additionally uses `install`, `stat`, `readlink` (coreutils) and `systemctl`; `pacman-conf` and `systemd-analyze` are used when available.

## Install

### Package (Arch Linux / CachyOS)

The repository contains a `PKGBUILD` for the package `healthy-mirrors-git`, which is built from the latest commit (the version is `r<number of commits>.<short hash>`; there are no release tags):

```bash
git clone https://github.com/mtriam/healthy-mirrors.git
cd healthy-mirrors
makepkg -si
sudo hm-setup --defaults   # start hm-daemon with the default settings (or: sudo hm-setup, to choose the options)
```

The package installs `hm`, `hm-daemon` and `hm-setup` to `/usr/bin` and `hm-daemon.service` to `/usr/lib/systemd/system`. Nothing is enabled automatically. The package `provides` and `conflicts` with `healthy-mirrors`. On upgrade the sandbox paths are regenerated and a running daemon is restarted; on removal the service is stopped and the `#UH#` markers are removed.

### hm-setup

`hm-setup` does the part that depends on your system:

- asks `hm --list` which mirrorlists exist and writes the matching sandbox paths into a drop-in (`/etc/systemd/system/hm-daemon.service.d/10-hm-paths.conf`),
- asks for the daemon options (see [Configuration](#configuration)) and writes the values that differ from the defaults to `hm-config.conf` in the same directory,
- enables and starts the service. **If the service does not stay up for 2 seconds, the previous settings and state are restored.**
- checks that `hm`, `hm-daemon` and every path component up to `/` are root-owned, not symlinks and not group/world-writable.
- checks the directories of the mirrorlists (the ones the service may write to): no symlink in the path, every component owned by root, none writable by others (an error). A component that is writable by its group only produces a warning with the `chmod g-w` command that fixes it.

| Command | Meaning |
|---|---|
| `hm-setup` | interactive: choose the options, then enable and start the service |
| `hm-setup --defaults` (or `-y`) | no questions: keep the current values (the built-in defaults on a first run), enable and start; this is what the [Quick start](#quick-start) uses |
| `hm-setup --refresh` | regenerate the sandbox paths and restart a running service (also after a change of `Include` lines in `pacman.conf`) |
| `hm-setup --remove` | stop and disable the service, remove the generated sandbox drop-in (settings are kept) |

## Update

```bash
cd healthy-mirrors
git pull --ff-only    # updates PKGBUILD and healthy-mirrors.install (makepkg itself fetches the program sources)
makepkg -si           # rebuilds and reinstalls the package; a running daemon is refreshed and restarted
```

- The version changes with every new commit.
- **Coming from an older manual installation** (the old `install-daemon.sh`, or an old `install.sh` that copied files to `/usr/local/bin`): `/usr/local/bin` comes before `/usr/bin` in `PATH`, and `/etc/systemd/system/hm-daemon.service` overrides the unit of the package. **Before the first `makepkg -si`**, remove the old files once:

  ```bash
  sudo systemctl disable --now hm-daemon.service
  sudo rm -f /etc/systemd/system/hm-daemon.service /usr/local/bin/hm /usr/local/bin/hm-daemon /usr/local/bin/hm-setup
  sudo systemctl daemon-reload
  hash -r
  ```

  Then install the package and set the daemon up again:

  ```bash
  makepkg -si && sudo hm-setup --defaults
  ```
- **Installation:** only the package (`makepkg -si`) is supported. `hm-setup` configures and starts the daemon, and the package refreshes its sandbox paths on every upgrade (`hm-setup --refresh`).
- `hm-setup --refresh` regenerates the sandbox paths (from the directories of the mirrorlists reported by `hm --list`) and restarts a running service. If the service does not start, the previous drop-ins and service state are restored.
- Restarting the daemon is safe: if it stops, the kernel releases all held `open()` requests, so `pacman` is never blocked. In the worst case, a `pacman` started during the restart runs with the existing mirror lists. This also holds when `hm` itself is terminated by the same stop.
- Settings made with a systemd drop-in (`/etc/systemd/system/hm-daemon.service.d/`), including those made with `hm-setup`, are kept.
- **Current behavior:** see [Exit status](#exit-status) for the exit statuses of `hm` (anything other than `0` means the lists are not fully up to date), [Blocking mode](#blocking-mode-deny_on) for what the daemon does with each of them, and the table in [Configuration](#configuration) for the defaults. A value set with `hm-setup` or a drop-in is kept on update.

## Uninstall

Package: `sudo pacman -Rns healthy-mirrors-git` (stops the service and removes the `#UH#` markers first).

Drop-ins (made with `hm-setup` or `systemctl edit`) are left in `/etc/systemd/system/hm-daemon.service.d/`, so your settings survive a later install; remove the directory manually if needed.

## Usage

**If the daemon is installed and running, no additional action is needed.** It runs `hm` automatically before matching programs read `pacman.conf` and the mirror lists.

### Manual use

Without the daemon, run `hm` manually before using the mirror lists, or use the `up` shell function described below.

```bash
hm
```

| Option | Meaning |
|---|---|
| `-c`, `--clean` | Remove the `#UH#` marker prefix from previously flagged `Server = ...` lines. It does not delete mirrors or restore a backup of the original mirrorlist files |
| `-n`, `--dry-run` | Show what would change (which mirrors would be disabled or enabled, which lists would be skipped, which lists are left as they are because their API is unavailable, which stale staging files removed, which mirrors are left as they are because the APIs do not know them) and the resulting summary, but write nothing and do not ask for `sudo`. Works together with `--clean` |
| `--list` | Print the mirrorlist files `hm` manages (the existing files from the `Include` lines of `pacman.conf`) and exit, without network access or writes. Fails if a mirrorlist is a symlink |
| `--notify-test` | Send a test desktop notification and exit |
| `-h`, `--help` | Show the help message |

`--list` and `--notify-test` cannot be combined with other options; `--dry-run` can be combined with `--clean`. Set `HM_NOTIFY=auto|always|never` to control desktop notifications on errors (default `auto`, see [Error notifications](#error-notifications); notifications are always off with `--dry-run` and `--list`).

Set `HM_MAX_SNAPSHOT_AGE=<seconds>` to change when `hm` warns about old Arch Linux status data (default `3600`, `0` = never, see [Health rules](#health-rules)).

Both `hm` and `hm --clean` compare the generated result with the current file before writing changes, so an unchanged run does not ask for `sudo`.

Example of a dry run:

```text
$ hm --dry-run
==== dry run: nothing is written ====
hm: would update /etc/pacman.d/cachyos-mirrorlist
    disable  https://mirror.example.org/cachyos/repo/$arch/$repo
hm: left as it is (not known to the API): /etc/pacman.d/mirrorlist: https://archlinux.cachyos.org/repo/$repo/os/$arch
==== mirror summary (on/off): cachyos-v4 (3/1) | cachyos (3/1) | arch (3/0, 1 other) ====
```

Exit status: `0`, `1`, `2` or `3`, see [Exit status](#exit-status).

### Shell function: `up`

The `up` function refreshes the healthy mirror list with `hm` and then runs a system upgrade, optionally installing the given packages. **The upgrade is started only if `hm` exits with status `0`**: on an error (`1`), when no list could be updated (`1`), when some lists were skipped (`2`) and when the mirror status of some API could not be obtained (`3`) it is not. In the last two cases you have seen `hm`'s warning; if you accept the lists as they were, run `sudo pacman -Syu` directly.

#### bash

```bash
echo 'up() { hm && sudo pacman -Syu "$@"; }' >> ~/.bashrc
source ~/.bashrc
```

The zsh variants below use the same syntax in bash (put them in `~/.bashrc`).

#### zsh

```zsh
echo 'up() { hm && sudo pacman -Syu "$@"; }' >> ~/.zshrc
source ~/.zshrc
```

#### fish

```fish
echo 'function up; hm; and sudo pacman -Syu $argv; end' >> ~/.config/fish/config.fish
source ~/.config/fish/config.fish
```

#### Variant: continue when some lists were skipped

If you prefer the previous behavior (only an error or a complete failure stops the upgrade; lists that `hm` skipped keep the state they had before), accept status `2` as well:

```zsh
up() { hm || [ $? -eq 2 ] && sudo pacman -Syu "$@"; }
```

```fish
function up; hm; or test $status -eq 2; and sudo pacman -Syu $argv; end
```

#### Variant: also continue when an API is unavailable

To match the `mirrors-partial` blocking mode of the daemon (an API outage is only a warning), accept status `3` too. `$?` is overwritten by every test, so it has to be saved in a variable first:

```zsh
up() { hm; local rc=$?; [ $rc -eq 0 ] || [ $rc -eq 2 ] || [ $rc -eq 3 ] || return $rc; sudo pacman -Syu "$@"; }
```

```fish
function up; hm; set -l rc $status; contains $rc 0 2 3; or return $rc; sudo pacman -Syu $argv; end
```

### Examples

Upgrade the system:

```bash
up
```

Install a package while upgrading the system:

```bash
up firefox
```

## hm-daemon

An optional systemd service that uses Linux fanotify to hold attempts to open `/etc/pacman.conf` (and other configured files). When a relevant process opens the file, the daemon runs `hm` first and releases the waiting `open()` once the script finishes, so the program reads the already updated mirror lists. No wrapper or alias is needed.

### What triggers `hm`

- `pacman` with a mirror-using operation: sync (`-S` / `--sync`; the read-only queries `-Ss`, `-Si`, `-Sl`, `-Sg`, `-Sc` do not trigger it unless `-y` or `-u` is given too), upgrade (`-U` / `--upgrade`) or a file-database refresh (`-F` together with `-y`, however spelled: `-Fy`, `-F -y`, `--files --refresh`, `--files -y`). Short options and the exact long names are recognized, also when a wrapper passes them separately or mixed; abbreviated long options (such as `--syn`) are not. Other operations, such as `pacman -Q`, `-T` or `--database`, do not trigger it.
- Processes whose name matches `SHELLY_RE` (default: `shelly.*`).
- AUR helpers matching `HELPERS_RE` (default: `yay|paru|pikaur|trizen|octopi`), only when started without options or with a sync/upgrade operation (recognized the same way as for `pacman`).

### Behavior

- While `hm` is running, other processes opening the monitored files are held as well, so nothing reads the mirror lists before they are updated. From the user's side, `pacman` simply waits at startup without any message.
- Requests from the daemon itself and from `hm` and its subprocesses are always allowed through, to avoid deadlocks.
- A cooldown (default 60 s) prevents `hm` from running repeatedly. It also applies after a failed, partial or timed-out run. It is measured from the end of the run.
- The `hm` timeout, the stop grace period and the periodic check use the monotonic clock, so a change of the system time (NTP correction after boot) cannot shorten or extend them; time spent suspended does not count as time `hm` has been running. The cooldown uses `CLOCK_BOOTTIME`: it is equally immune to changes of the system time, but it keeps counting while the system is suspended, so a program started after a resume is checked again if the cooldown ran out during the sleep.
- **By default (`DENY_ON=off`) the daemon never blocks**: it guarantees a check before the operation, not that it succeeds. Whatever the result of `hm`, the waiting programs are released and continue with the existing mirror lists; a failure, a skipped list or an unavailable mirror status is shown as a warning in the journal and a desktop notification. `hm` leaves the mirrorlists as they were when it fails (they keep the state of the last successful run). **In a blocking mode** (see [Blocking mode](#blocking-mode-deny_on)) the daemon blocks the triggering programs on the results that the mode selects. For example with `DENY_ON=mirrors-partial`, when the mirror status was obtained but the lists could not be brought up to date (`hm` found no healthy mirror, exit `1`, or skipped some lists, exit `2`), they fail with `EPERM`; a retry within the cooldown goes through. In that mode, an unavailable mirror status (exit `3`, an API is down), an `hm` timeout or an `hm` that cannot be started do not block.
- The daemon logs the outcome by `hm`'s exit status:
  - `0`: `hm finished OK`,
  - `2` (some lists skipped, the others updated): `hm skipped some mirror lists (exit code 2)` at warning priority. This is not logged as a failure,
  - `3` (the mirror status of at least one API could not be obtained): `hm could not get the mirror status (exit code 3)` at warning priority. This is not logged as a failure either,
  - `-15` or `143` (`hm` was terminated by `SIGTERM`, typically because the service is being stopped): `hm was terminated (exit code N)` at warning priority; nothing is blocked because of it,
  - anything else: `hm FAILED (exit code N)` or `hm timed out` at error priority.
- A run in which `hm` used the fallback CachyOS API ends with exit status `0` and is logged as `hm finished OK`; the warning that names the reason is part of the `hm` output that the daemon writes to the journal before it.
- On timeout (default 45 s) `hm` is killed together with its child processes. Children are found through their parent links, also when they moved to another session or process group; a process that detaches completely from `hm`'s process tree (double fork) is not tracked, which `hm` never does.
- If a watched file is replaced (editor, `sed -i`, package update), the daemon re-marks the new file immediately via an inotify watch on its directory. A slow periodic check (`RECHECK`) is kept as a safety net. If a watched path is a symlink, replacement of its target is found only by that periodic check (and not at all with `RECHECK=0`).
- On stop (`SIGTERM`/`SIGINT`) the daemon starts no new `hm` runs, lets a running `hm` finish for up to `STOP_GRACE` seconds, releases all held requests (never denies them, not even when `hm` is terminated at the same moment: systemd sends `SIGTERM` to the whole service, `hm` included) and exits. `hm` defers `SIGTERM`/`SIGINT`/`SIGHUP` while it replaces mirrorlists, so a stop cannot interrupt an update halfway.
- At most `MAX_HELD` requests are held while `hm` runs; further ones are let through, so a flood of local processes cannot exhaust the daemon's file descriptors. This trades strict enforcement for availability: requests beyond the limit may proceed with the previous mirror lists.
- Invalid configuration (see the table below) stops the daemon at startup with a message that names the variable. Unrecoverable `fanotify`/`inotify` errors do the same at runtime.
- Exit status: `0` after a requested stop, `1` for invalid configuration or an infrastructure error, `2` for an unexpected internal error (the traceback is in the journal). Before exiting after an error the daemon answers the requests it still holds; whatever is left, the kernel allows when the daemon's `fanotify` descriptor is closed, so `pacman` cannot hang because the daemon died. systemd restarts the service.
- A malfunction while classifying a single request (for example an unreadable `/proc` entry) is logged and that request is let through without triggering `hm`; the daemon keeps running.

### Blocking mode (`DENY_ON`)

`DENY_ON` decides what happens to the programs that wait for `hm` when the lists could not be brought up to date. The default, `off`, never blocks: the programs continue with the existing lists and the problem is only logged and notified. The blocking modes make sure that **nothing runs on lists that `hm` knows to be bad**; `mirrors-partial` does this without making an unreachable API a reason to stop. A result of `hm` falls into one of these classes:

- **no healthy mirror / error**: `hm` exit `1`,
- **partial**: `hm` exit `2` (some lists skipped),
- **API unavailable**: `hm` exit `3` (at least one API could not be used),
- **infrastructure**: `hm` timed out or could not be started.

| `DENY_ON` | `hm` exit `0` | `hm` exit `2` (some lists skipped) | `hm` exit `1` (no healthy mirror / error) | `hm` exit `3` (API unavailable) | timeout, `hm` cannot be started |
|---|---|---|---|---|---|
| `off` (default) | continue | continue | continue | continue | continue |
| `mirrors` | continue | continue | **blocked** | continue | continue |
| `mirrors-partial` | continue | **blocked** | **blocked** | continue | continue |
| `failure` | continue | continue | **blocked** | **blocked** | **blocked** |
| `partial` | continue | **blocked** | **blocked** | **blocked** | **blocked** |

`mirrors` and `mirrors-partial` block only on a verdict about the mirrors: the API answered, and what it said leaves a list without usable healthy mirrors. They never block because of the network. `failure` and `partial` are the strict modes: they block whenever the check did not fully succeed, whatever the reason (also when only one of the two APIs was unavailable). `partial` additionally blocks on a single skipped list. `off`, the default, never blocks. If one list is permanently skipped (for example because the API data for it is wrong), `mirrors-partial` and `partial` make every first start fail once; `mirrors` or `failure` is the better choice then. Change it with `sudo hm-setup` or with a systemd drop-in:

```bash
sudo systemctl edit hm-daemon.service
```

```ini
[Service]
Environment="DENY_ON=mirrors"
```

What "blocked" means: the daemon answers the waiting `open()` of `/etc/pacman.conf` with `FAN_DENY`, so it fails with `EPERM` and the program stops before it reads any mirror list. `pacman` reports something like `error: could not open file /etc/pacman.conf: Operation not permitted`. That message alone does not say why, so the reason is shown elsewhere (see below).

**Retry within the cooldown.** After a blocked run the cooldown starts. A program started again within `COOLDOWN` seconds (default 60) is **let through, without a new `hm` run**: it continues with the existing, not fully updated lists. This is the deliberate way to say "I know, upgrade anyway". After the cooldown expires the next start runs `hm` again, which may succeed in the meantime. With `COOLDOWN=0` there is no such window: a blocked program stays blocked until a check succeeds (the daemon warns about this combination at startup).

**Who is blocked.** Only processes that would trigger `hm` themselves (`pacman -Syu`, `yay`, `shelly`, ... see [What triggers `hm`](#what-triggers-hm)). Any other process that happens to open the file while `hm` runs (an editor, `cat`, `pacman -Q`) is held for the duration of the run like before, but is always allowed afterwards.

**How you are told.**

- Desktop notification (when `hm` is not run in a terminal, see [Error notifications](#error-notifications)): the daemon tells `hm` that blocking is on, so `hm`'s notification and its journal output add: *Programs waiting for this check were blocked (DENY_ON=...). Starting the program again within N s lets it continue with the existing mirror lists.* The sentence is added only when the mode really blocks for that outcome; with an API outage in the `mirrors-partial` mode you get the notification (`hm: mirror status unavailable`) without it.
- Journal (`journalctl -u hm-daemon.service`): `hm FAILED (exit code N)`, `hm skipped some mirror lists (exit code 2)` or `hm could not get the mirror status (exit code 3)`, followed, when something was blocked, by `denying X of Y held open() calls (DENY_ON=..., pid ...): they fail with EPERM; starting the program again within N s lets it continue with the existing mirror lists`.

**What is never blocked.**

- With the default `DENY_ON=off`, nothing is blocked.
- Stopping or restarting the daemon (`SIGTERM`, the end of `STOP_GRACE`) releases everything. A stop is not a failure of `hm`. This includes the case that `hm` is terminated by the same stop (exit code `-15` or `143`, logged as `hm was terminated`).
- Requests beyond `MAX_HELD` are let through (availability over strictness).
- If the daemon dies, the kernel allows all outstanding requests.
- Programs that are not recognized as clients, and the operations that do not trigger `hm` (`pacman -Q`, ...).
- A program that already has `pacman.conf` open or has read the lists before the daemon started: the guard only sees `open()` calls.
- A run that used the fallback CachyOS API: it still ends with status `0`.
- In the `mirrors` and `mirrors-partial` modes: an API outage (exit `3`), a `hm` timeout and an `hm` that cannot be started.

Known limitations of blocking mode:

- In the modes that block on a **timeout** (`failure`, `partial`) `hm` is killed and cannot send a desktop notification; the denial then shows up only as `EPERM` in the program and in the journal.
- The blocked program has no way to learn from the failed `open()` how long to wait; look at the notification or the journal.
- Process names are not authenticated (see [Security](#security)): this protects against forgetting, not against a local user who wants to bypass it.

### Configuration

The easy way is the interactive setup, which explains every option, offers the current value as the default and validates your answers with the same rules as the daemon:

```bash
sudo hm-setup
```

For each option it shows a colored description (with a table of values for `DENY_ON`) and an overview and summary table. It asks for `DENY_ON`, `COOLDOWN`, `HM_TIMEOUT`, `HELPERS_RE`, `SHELLY_RE`, `WATCH`, `MAX_HELD`, `STOP_GRACE` and `RECHECK` (press Enter to keep the value in brackets, type `default` to restore the built-in default), shows a summary and applies it only after you confirm. The answers are written to `/etc/systemd/system/hm-daemon.service.d/hm-config.conf` (only the values that differ from the defaults; if none do, the file is removed), then the service is enabled and restarted. **If the service does not start with the new settings, the previous settings are restored.** You can run it again at any time; the current values are read back from that file. `HM` (the path of the script) is not offered, because `hm-setup` verifies that path and the sandbox is generated for it. A terminal is required (`hm-setup --defaults` works without one).

Settings made by hand with `systemctl edit` (`override.conf`) sort after `hm-config.conf` and win over it; `hm-setup` warns if such a file sets the same options.

To set variables by hand instead, use a systemd drop-in:

```bash
sudo systemctl edit hm-daemon.service
```

```ini
[Service]
Environment="COOLDOWN=600"
Environment="HELPERS_RE=yay|paru"
```

| Variable | Default | Meaning |
|---|---|---|
| `HM` | `/usr/bin/hm` | Script to run (absolute path); the unit sets it to the installed path |
| `HM_TIMEOUT` | `45` | Seconds before `hm` is killed (> 0). One run can take up to 30 s on a very slow network (three downloads, each limited to 10 s), so keep it above that |
| `COOLDOWN` | `60` | Minimum seconds between `hm` runs (≥ 0). In blocking mode also the window in which a blocked program can be started again |
| `WATCH` | `/etc/pacman.conf` | Files to monitor (colon-separated, at least one) |
| `SHELLY_RE` | `shelly.*` | Process names that always trigger `hm` (regular expression) |
| `HELPERS_RE` | `yay\|paru\|pikaur\|trizen\|octopi` | AUR helpers and frontends that trigger `hm` when run bare or with a sync/upgrade operation (regular expression) |
| `RECHECK` | `600` | Safety-net check (seconds) that every watched file is still marked and the directory watches exist; `0` disables it (≥ 0). Replacements are normally detected immediately via inotify |
| `MAX_HELD` | `256` | Maximum number of `open()` calls held while `hm` runs; further ones are let through (integer ≥ 1) |
| `STOP_GRACE` | `5` | Seconds a running `hm` may finish when the service is stopped (≥ 0) |
| `DENY_ON` | `off` | `off`, `mirrors`, `mirrors-partial`, `failure` or `partial`: when to block the programs that triggered a `hm` run, see [Blocking mode](#blocking-mode-deny_on) |

Numbers must be finite; a value that does not match its constraint makes the service fail to start with a message such as `invalid MAX_HELD='0': must be an integer >= 1`. An unknown `DENY_ON` value is rejected the same way (`invalid DENY_ON='abc': must be one of off, mirrors, mirrors-partial, failure, partial`).

### Security

The daemon runs as root and executes `hm` as root (`/usr/bin/hm` from the package). `hm` and its parent directories must be owned by root, must not be symlinks and must not be writable by group or others; `hm-setup` checks this when it starts the service.

The service is sandboxed with `ProtectSystem=strict`, `NoNewPrivileges`, `ProtectHome=read-only`, private `/tmp` and `/dev`, protected kernel interfaces, no writable-and-executable memory (`MemoryDenyWriteExecute`), a `/proc` that shows only process directories (`ProcSubset=pid`) and a restricted set of address families. It may write only to the directories of the managed mirrorlists (`hm` replaces files by rename, which needs directory access). Inside them, `hooks/` and `gnupg/` (pacman runs hooks as root; `gnupg` is the package keyring) and any `HookDir`/`GPGDir` reported by `pacman-conf` are read-only. The unit with its drop-ins (`systemctl cat hm-daemon.service`) has a comment for every non-obvious setting.

Capabilities are limited to three, all verified to be necessary:

| Capability | Why |
|---|---|
| `CAP_SYS_ADMIN` | `fanotify_init` with permission events (without it: `fanotify_init: Operation not permitted`) |
| `CAP_SETUID`, `CAP_SETGID` | `hm` switches to the logged-in user with `setpriv` to show desktop notifications (without them `setpriv` fails) |

Blocking mode needs no additional capability or unit change: `FAN_DENY` is an answer to the same permission events the daemon already receives.

`Restart=always` keeps the guard running if it is killed; `StartLimitBurst=5` within 60 s turns a permanent startup error into a visible failed state.

Process names are not authenticated: any local process named `pacman` (or matching `SHELLY_RE`/`HELPERS_RE`) that opens `pacman.conf` with a sync operation can trigger `hm`, at most once per `COOLDOWN`. This gives no privileges, because `hm` takes no input from the triggering process, but it can delay other `pacman` runs for the duration of one `hm` run. In blocking mode such a process can additionally make a *failed* run deny other triggering programs that are held at that moment, and a process named like a non-client is never denied. This is a convenience guard, not an access control mechanism.

`hm` takes its API addresses from constants in the script, not from the environment or the command line, so neither a user nor a process that triggers the daemon can point a root run of `hm` at another server.

## Error notifications

When `hm` is not run in a terminal (for example by `hm-daemon`, or from a keybinding), errors are also shown as desktop notifications: failed downloads (of both CachyOS addresses, or of the Arch Linux API, notification `hm: mirror status unavailable`, exit status `3`, also when only one of the APIs failed; the notification names it and the lists left unchanged), unparsable or broken API responses (also exit status `3`), failed `sudo` authentication, symlinked mirrorlists, and lists that were left unchanged (one notification names all of them, see [What it does](#what-it-does)). In a terminal the error is printed as usual and no notification is sent.

Using the fallback CachyOS API is not an error and sends no notification; it is only printed (and so ends up in the journal when `hm` is started by the daemon).

- When run as a regular user, `hm` calls `notify-send` directly.
- When run as root (by the daemon), `hm` notifies every active user session, using `setpriv` to switch to that user. Delivery results and failures are written to the journal (`journalctl -u hm-daemon.service`).
- When the daemon runs in a [blocking mode](#blocking-mode-deny_on) and the outcome blocks programs, the notification and the journal output also say so, and for how many seconds a retry gets through. When the outcome does not block in the configured mode (for example an API outage in the `mirrors-partial` mode), the notification is still shown but does not contain that sentence.
- Control: `HM_NOTIFY=auto|always|never` (default `auto`). Notifications are always off with `--dry-run` and `--list`. Send a test notification with `hm --notify-test`.

## Diagnostics

To follow the daemon logs in real time:

```bash
journalctl -fu hm-daemon.service
```

Each `open()` is logged with the process name and whether it triggered `hm` (`trigger=True/False`, `cooldown=True/False`). The command line is logged only for `pacman`, AUR helpers and `shelly`; any other process that opens the file is logged by name only and its command line is not even read. A triggering open is followed by `started`, the `hm` output, `hm finished OK`, `hm skipped some mirror lists (exit code 2)`, `hm could not get the mirror status (exit code 3)`, `hm was terminated (exit code N)` or `hm FAILED (exit code N)`, and `releasing ... (hm exited with code N)`. In blocking mode a line `denying X of Y held open() calls ...` follows when requests were denied.

Warnings and errors carry a journal priority, so problems can be listed directly:

```bash
journalctl -u hm-daemon.service -p warning   # hm failures, skipped lists, API outages, terminations, denials, timeouts, hold limit, configuration and infrastructure errors
```

To see whether `hm` has recently had to use the fallback CachyOS API, search the `hm` output in the journal:

```bash
journalctl -u hm-daemon.service | grep 'using the fallback'
```

To see exactly what the service is allowed to do:

```bash
systemctl show hm-daemon.service -p ReadWritePaths -p ReadOnlyPaths -p CapabilityBoundingSet
systemd-analyze security hm-daemon.service
```

## Tests

There are two test scripts. Neither writes to `/etc` or needs the daemon to be installed.

### hm-daemon (`test-hm-daemon.sh`)

`test-hm-daemon.sh` exercises `hm-daemon` against a scratch file in `/tmp`. It never touches `/etc/pacman.conf`, the installed service or the mirrorlists: it starts its own daemon instances (with `COOLDOWN=0`, `RECHECK=0` and a stub instead of `hm`) and uses a small script named `pacman` that opens the file as a fake client. Test 9 imports `hm-daemon` as a module (nothing is started) to check how command lines are classified. The `hm` stubs exit with `1` (error / no healthy mirror), `2` (some lists skipped) or `3` (mirror status unavailable), like the real `hm`.

```bash
./test-hm-daemon.sh                      # uses ./hm-daemon
./test-hm-daemon.sh /path/to/hm-daemon
```

The script re-runs itself with `sudo` (fanotify permission events need root). It needs `python3`, `awk`, `pkill`/`pgrep` (procps-ng), `setsid` and `timeout` (util-linux, coreutils), plus a kernel with fanotify permission events.

| # | What is checked |
|---|---|
| 1 | The mark follows a replaced file (`mv`, `sed -i`, `rm` + create, `ln -f`, in-place write): after each change a fake `pacman --sync` still triggers `hm` |
| 2 | `SIGTERM` while a request is held: the request is released after `STOP_GRACE`, the daemon exits with code 0 and the stub `hm` is killed |
| 3 | `SIGKILL` of the daemon while six requests are held: the kernel lets all of them through |
| 4 | `MAX_HELD`: with a limit of 5, exactly 5 of 12 concurrent requests are held, the rest pass |
| 5 | `hm` cannot be started: the request is not left blocked and the error is logged |
| 6 | `hm` exceeds `HM_TIMEOUT` and has a child in another session: both are killed and the request is released |
| 7 | Invalid configuration (`MAX_HELD=0`, `HM_TIMEOUT=nan`, `DENY_ON=abc`): the daemon exits with status 1 and names the variable |
| 8 | A symlinked watch path with `RECHECK=0` produces a warning that replacement will not be detected |
| 9 | Classification of 42 command lines: short and long `pacman` options (including `-F -y`, `--files -y`, `-b/path`), AUR helpers, `shelly`, other programs |
| 10 | The log names every process that opens the file, but shows command lines only for `pacman`, AUR helpers and `shelly` |
| 11 | Cooldown: a fresh daemon starts `hm` for the first request, a second request within the cooldown does not start it again |
| 12 | `hm` exits with an error (`1`): the request is released and the failure is logged at error priority |
| 13 | `hm` exits with `2` and `DENY_ON=off`: the request is released, logged as a warning and not as a failure |
| 14 | `DENY_ON=failure`: exit `2` is let through, a failure is denied (`EPERM`) and logged |
| 15 | `DENY_ON=partial`: both exit `2` and a failure are denied |
| 16 | Only triggering processes are denied: a `cat` that was held during the same run is allowed and reads the file (`denying 1 of 2`) |
| 17 | A retry within the cooldown goes through, and `hm` is not started again |
| 18 | `hm` timeout and `hm` that cannot be started are denied too (`DENY_ON=failure`) |
| 19 | Stopping the daemon with a held request never denies it |
| 20 | `hm` receives `HM_DENY_ON` and `HM_DENY_RETRY` in deny mode, and neither otherwise (also not inherited from the daemon's environment) |
| 21 | `DENY_ON` together with `COOLDOWN=0` produces a warning at startup |
| 22 | The default is `DENY_ON=off`: without the variable even a failure is not denied and the startup log announces no deny mode |
| 23 | A stop that also terminates `hm` (as systemd does for the whole service) never denies: the held request is allowed and `hm was terminated` is logged as a warning |
| 24 | `hm` exits with `3` (mirror status unavailable): the default mode does not deny, and the outcome is logged as a warning, not as a failure |
| 25 | `DENY_ON=mirrors`: exit `1` is denied, exit `2` and exit `3` are let through |
| 26 | `DENY_ON=mirrors-partial` denies exit `2`; `failure` and `partial` also deny exit `3` |
| 27 | In the `mirrors` and `mirrors-partial` modes a `hm` timeout and a `hm` that cannot be started are not denied |

A successful run ends with `passed: 64, failed: 0` and exit status 0. Tests 1, 2 and 6 depend on timing (for example, in test 1 the new inode has to be re-marked before the fake client opens the file; a 0.2 s margin is used), as do tests 16, 19 and 23. If a single case fails on a heavily loaded system, run the script again before investigating.

### API fallback and API comparison (`test-hm-api.sh`)

`test-hm-api.sh` tests the CachyOS API fallback of `hm`, the independence of the two APIs, checks that the two CachyOS APIs give the same result and measures which of them answers faster. It needs no root: `hm` is only run with `--dry-run` (nothing is written, no `sudo`). It does read the real `/etc/pacman.conf` and the mirrorlists it includes, so it also needs a working setup (`hm --list` must succeed). The API addresses are read from the `hm` file itself, so the test cannot drift from it.

```bash
./test-hm-api.sh                  # uses ./hm; part 2 downloads the real APIs once
./test-hm-api.sh --offline        # part 1 only, no network needed
./test-hm-api.sh /path/to/hm
```

Part 1 replaces `curl` with a stub that serves canned data; part 2 downloads the real data once and feeds the same snapshots to `hm`, so the comparison is not disturbed by the data changing between two downloads; part 3 times the real addresses.

| # | What is checked |
|---|---|
| 1 | The primary API works: the fallback is not requested and not mentioned |
| 2 | The primary download fails: the fallback is used; the message names both addresses and the reason; the result is identical to the one with the primary API |
| 3 | The primary answers with something that is not mirror data: fallback used, reason named, same result |
| 4 | The primary has more than half of its entries malformed: fallback used, reason named, same result |
| 5 | Both CachyOS addresses and the Arch Linux API unusable: no list can be checked, exit status 3 (mirror status unavailable), `cannot get the mirror status:` with every API named (`CachyOS:`, `Arch Linux:`) and both CachyOS addresses, no claim that a fallback is used |
| 6 | The Arch Linux API has no fallback: its failure makes the Arch list `ERR` (exit status 3) |
| 7 | (live) The two real APIs give the same result: the same known mirrors and the same healthy mirrors per architecture (`x86_64`, `x86_64_v3`, `x86_64_v4`), and `hm` decides the same for the mirrorlists of this system. Skipped with `--offline` or without network |
| 8 | (live) Response time: each real API is downloaded 3 times (after a warm-up request, alternating which goes first). It passes if every download got HTTP 200; the median and fastest times are printed as notes. Skipped with `--offline` or without network |
| 9 | The Arch Linux API is down, the CachyOS API works: the CachyOS lists are evaluated normally, the Arch list is left unchanged and marked `ERR`, the warning names the Arch Linux API and the reason, exit status 3 |
| 10 | Both CachyOS addresses are down, the Arch Linux API works: the Arch list is evaluated normally, the CachyOS lists are left unchanged and marked `ERR`, the warning names CachyOS and both addresses, exit status 3 |
| 11 | Lists without an API (for example `chaotic-mirrorlist`) are never touched and never marked `ERR`, whichever API is down |
| 12 | An API that no managed list uses is not downloaded, and its outage does not matter (skipped on systems that have both CachyOS and Arch Linux lists) |
| 13 | One malformed CachyOS entry (a `url` without `checks`) among valid ones: it is reported, and its mirror is not treated as known, so it stays active and its list is not skipped |
| 14 | The same for the Arch Linux API (an entry without `protocol`) |
| 15 | Old Arch Linux status data (`last_check`): a warning is printed and nothing else changes; fresh data, data without `last_check` and `HM_MAX_SNAPSHOT_AGE=0` print none |

Test 7 prints a `NOTE` line on whether the two responses are also identical byte for byte after key normalization (`jq -S`); a difference in fields that `hm` does not use is not a failure. The two real APIs are downloaded seconds apart, so if test 7 fails, run it again before investigating. The jq filters in the test's `derive` function copy those in `hm`; if you change the health rules in `hm`, change them there as well.

Test 8 prints, for each address, the median time to first byte, the median total time and the fastest total time, and a line saying which API was faster by the median total time. Timings never fail the test: they depend on the network and on the moment, so run it again, and from different networks, before you change the order of the two addresses (`RUNS` at the top of the script sets the number of downloads, `REQUEST_DELAY` the pause between them).

A successful run ends with `passed: N, failed: 0` and exit status 0 (`skipped` counts the live part when it did not run).

### What the tests do not cover

Neither script covers mirror evaluation and transactional updates of `hm` with real writes, desktop notifications, the systemd sandbox or the installer and `hm-setup`. Check those with:

```bash
hm --dry-run; echo "exit=$?"     # what a run would change, nothing is written; 0, 1, 2 or 3
hm --notify-test                  # notification path of a regular user
sudo hm; echo "exit=$?"           # real run; then: grep -c '^#UH#' /etc/pacman.d/*mirrorlist*
sudo hm --clean                   # removes the markers again
journalctl -fu hm-daemon.service  # watch the daemon, e.g. while running `pacman -Sp firefox`
```

To try the blocking mode by hand (it is off by default; enable a mode with `sudo hm-setup`), make `hm` report a bad result, for example by choosing `DENY_ON=partial` and going offline (exit `3`, blocked only in the strict modes), run `pacman -Sy` and watch the `denying ...` line in the journal; run it again within `COOLDOWN` seconds to see it pass. With the default `DENY_ON=off`, and in the `mirrors` and `mirrors-partial` modes, going offline only produces the warning `hm could not get the mirror status (exit code 3)` and the program continues.

### Mirrorlist handling (`test-hm-lists.sh`)

`./test-hm-lists.sh` runs a copy of `hm` against temporary mirrorlists with a mocked API. It needs no root, network or real `pacman.conf`.

## Repository files

| File | Purpose |
|---|---|
| `hm` | The mirror health check |
| `hm-daemon` | The optional fanotify service that runs `hm` before `pacman`/`shelly` read the mirror lists |
| `hm-daemon.service` | The hardened systemd unit of the daemon |
| `hm-setup` | Configures (interactively), starts, refreshes or removes the service |
| `PKGBUILD`, `healthy-mirrors.install` | Arch Linux package |
| `test-hm-daemon.sh` | Tests for the daemon |
| `test-hm-api.sh` | Tests for the CachyOS API fallback of `hm`, the independence of the two APIs and a comparison of the two CachyOS APIs |
| `docs/` | Images used in this README |

## License

See [LICENSE](LICENSE).
