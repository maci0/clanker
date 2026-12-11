#!/usr/bin/env bash
set -euo pipefail

# Portable stand-in for `readlink -f`: macOS ships a BSD readlink with no
# `-f`, and every `readlink -f` here died under `set -euo pipefail` on a
# Mac. The target need not exist (state/ is created on first run), so an
# unresolvable path falls back to the spelling it was given.
resolve_path() {
    local p="$1" depth=0 link dir base phys
    # Follow a symlinked final component, which is the whole point. `state`,
    # `.local` and `.agents` are symlinks into the storage root: resolving only
    # the directory part left the link in place, the parent of an unresolved
    # `state` is the checkout, and every run was then refused as a backup root
    # inside the checkout -- the one arrangement the script exists to support
    # was the one it could not see. The same held for the installed
    # `~/.local/bin/clanker-state-backup` launcher, a link to this script, so
    # the checkout it derives came out as the bin directory. Relative targets
    # compose against the link's directory, as the kernel resolves them.
    while [ -L "$p" ] && [ "$depth" -lt 32 ]; do
        link=$(readlink -- "$p")
        if [ "${link#/}" = "$link" ]; then
            p="$(dirname -- "$p")/$link"
        else
            p="$link"
        fi
        depth=$((depth + 1))
    done
    # Then the directory part goes physical (macOS spells /tmp as a link, a
    # mounted volume has a device-real path), and a directory target is
    # entered so the answer is that directory's own physical path. A path that
    # does not exist yet keeps the spelling it was given, since a store is
    # created on first run and there is nothing to resolve.
    dir=$(dirname -- "$p")
    base=$(basename -- "$p")
    if [ ! -d "$dir" ]; then
        printf '%s\n' "$p"
        return 0
    fi
    phys=$(cd -- "$dir" && pwd -P)
    if [ -d "$phys/$base" ]; then
        (cd -- "$phys/$base" && pwd -P) 2>/dev/null ||
            printf '%s/%s\n' "$phys" "$base"
        return 0
    fi
    printf '%s/%s\n' "$phys" "$base"
}

script_path=$(resolve_path "$0")
script_dir=$(dirname -- "$script_path")

# Where the launchers go. XDG first, then the historical `~/.local/bin` this
# script has always used, then a macOS HOME that has neither -- a default
# macOS PATH carries /usr/local/bin and the Homebrew prefix but NOT
# `~/.local/bin`, so hardcoding the Linux answer linked two launchers a macOS
# operator could not run by name and had to call by path.
user_bin="${XDG_BIN_HOME:-${HOME:?}/.local/bin}"
mkdir -p "$user_bin"
ln -sfn "$script_dir/backup-state.sh" "$user_bin/clanker-state-backup"
# The weekly restore drill is part of the same install: a backup that has
# never been restored is a hypothesis, and nothing else runs
# verify-backup.sh on its own (ADR 0008: nothing fires alone).
ln -sfn "$script_dir/verify-backup.sh" "$user_bin/clanker-state-verify"

# A launcher nobody can name is a broken install, and the link succeeding is
# exactly what makes it look whole. Probe PATH for the directory rather than
# assuming the platform: this is the same capability probe the systemd branch
# below runs, applied to the half that works everywhere.
case ":${PATH:-}:" in
    *":$user_bin:"*) ;;
    *)
        printf 'warning: %s is not on PATH, so clanker-state-backup and clanker-state-verify need it by full path\n' \
            "$user_bin" >&2
        # shellcheck disable=SC2016 # $PATH is printed literally, not expanded
        printf 'hint: add it with export PATH="%s:$PATH"\n' "$user_bin" >&2
        ;;
esac

# The launchers above work anywhere; the schedule does not. macOS is a claimed
# platform for the harness and ships no systemd at all, where the old
# unconditional `systemctl` died under `set -e` with a bare "command not
# found" *after* the launchers were already linked, so the run read as a failed
# install and the operator could not tell what had landed. Probe the capability
# rather than the OS name, and install the half that exists.
if command -v systemctl >/dev/null 2>&1; then
    have_systemd=1
else
    have_systemd=0
fi

if [ "$have_systemd" -eq 1 ]; then
    # `systemctl link` fails with "File exists" when the unit is already
    # linked, so a plain second run of this script exits 1 instead of
    # converging. Link only when the unit is missing from the user unit dir or
    # points at a different checkout, and replace a stale link (the checkout
    # moved) first.
    user_units="${XDG_CONFIG_HOME:-${HOME:?set HOME or XDG_CONFIG_HOME}/.config}/systemd/user"
    mkdir -p "$user_units"

    link_unit() {
        local unit="$1"
        local target
        target=$(resolve_path "$script_dir/systemd/$unit")
        local link_path="$user_units/$unit"
        if [ "$(readlink -- "$link_path" 2>/dev/null || true)" = "$target" ]; then
            return 0
        fi
        rm -f -- "$link_path"
        systemctl --user link "$script_dir/systemd/$unit"
    }
    link_unit clanker-state-backup.service
    link_unit clanker-state-backup.timer
    link_unit clanker-state-verify.service
    link_unit clanker-state-verify.timer

    # A unit expands no variable in `ExecStart=`, so the two service files name
    # the launcher directory literally, and they name the same one the two
    # branches above had to agree on. The unit files are the shipped defaults for
    # the un-overridden install; when XDG_BIN_HOME moves the launchers, a
    # timer that still ran `%h/.local/bin/clanker-state-backup` failed on a path
    # the installer had just stopped creating -- scheduled backups silently off,
    # which is the failure this whole install exists to prevent. Point the linked
    # units at the directory the launchers actually landed in. Editing the linked
    # copy in place would follow the symlink back into the checkout, so the
    # content is written through a real file the link is re-pointed at.
    if [ "$user_bin" != "${HOME:-}/.local/bin" ]; then
        for unit in clanker-state-backup.service clanker-state-verify.service; do
            src="$script_dir/systemd/$unit"
            dst="$user_units/$unit"
            # `\|` is a GNU sed extension BSD sed (macOS) rejects, so the
            # launcher name is captured rather than alternated over. Only a line
            # already naming a clanker-state launcher is rewritten; any other
            # ExecStart in the file is left alone.
            sed "s|^ExecStart=\(.*/\)\(clanker-state-[a-z]*\)$|ExecStart=$user_bin/\2|" \
                "$src" > "$user_units/.$unit.override" || continue
            rm -f -- "$dst"
            mv -- "$user_units/.$unit.override" "$dst"
            systemctl --user link "$dst" 2>/dev/null || true
        done
    fi
fi

# Both units read their configuration from here (EnvironmentFile=). A user
# service does not inherit the login shell's environment, so an export in a
# profile never reaches the timer; writing the file is the only way to set
# CLANKER_BACKUP_OFFSITE_DEST or CLANKER_BACKUP_RETENTION_DAYS for a scheduled
# run. Written once, never overwritten: this is the operator's file, and a
# reinstall must not drop a destination they set.
#
# The path is `$HOME/.config/clanker`, not `$XDG_CONFIG_HOME/clanker`, and that
# is the whole point: a unit cannot expand a variable in `EnvironmentFile=`
# (no shell, no `$XDG_CONFIG_HOME`), so the two units name
# `-%h/.config/clanker/backup.env` literally. Honoring XDG here wrote the
# operator's file somewhere no unit reads, and `EnvironmentFile=-` tolerates
# the miss, so a destination set in it configured a second failure domain that
# silently never existed. `clanker doctor` reads this same path for the same
# reason. The unit *directory* below still follows XDG, because the systemd
# user manager does resolve that one.
backup_env_dir="${HOME:?set HOME}/.config/clanker"
backup_env="$backup_env_dir/backup.env"
mkdir -p "$backup_env_dir"
if [ ! -e "$backup_env" ]; then
    # Owner-only, like every other file here that names a machine: the
    # destination it carries can be `user@host:/vol/...`, which is a hostname
    # and a username, and the drill's exit code says whether the second failure
    # domain exists. Written through a umask-tightened subshell so the file is
    # never briefly world-readable, not just chmod-ed after the fact.
    ( umask 077 && cat >"$backup_env" ) <<'EOF'
# Configuration for clanker-state-backup.service / clanker-state-verify.service.
# Read by systemd (EnvironmentFile=); a shell export does NOT reach the timer.
# KEY=value, one per line, no `export`. See scripts/README.md.

# Second failure domain: an rsync destination outside the storage root, e.g.
# /mnt/second-disk/clanker-backups or user@host:/vol/clanker-backups. Unset
# means every copy shares the store's disk.
#CLANKER_BACKUP_OFFSITE_DEST=

# Delete snapshots older than this many days. 0 keeps every snapshot.
#CLANKER_BACKUP_RETENTION_DAYS=30

# Newest snapshots always kept, however old. Default 7; 0 disables the floor.
#CLANKER_BACKUP_MIN_KEEP=7

# How old the newest snapshot may be before the weekly restore drill fails.
# Four missed 30-minute intervals. Default 7200.
#CLANKER_BACKUP_MAX_AGE_SECONDS=7200

# Where the drill looks for snapshots when the usual
# <storage_root>/backups is not where they are. Only the drill reads it;
# backup-state.sh derives the root from where `state` resolves to.
#CLANKER_BACKUP_ROOT=/mnt/second-disk/backups

# Where the drill copies a snapshot out to while checking it. Empty means a
# `restore-verify` directory beside the store: the copy is store-sized, and
# $TMPDIR is a tmpfs on a stock Linux box, so a restore staged there is RAM.
#CLANKER_VERIFY_SCRATCH_DIR=
EOF
    printf 'wrote %s\n' "$backup_env"
fi

# An earlier installer also wrote a `state-backup.env` and pointed the docs
# there, while the units only ever read `backup.env`: a destination set in that
# file was never read by the timer, so the second failure domain silently did
# not exist. Say so rather than deleting it -- it may hold the only copy of a
# destination the operator thought they had configured.
if [ -e "$backup_env_dir/state-backup.env" ]; then
    printf 'warning: %s/state-backup.env is not read by any unit; move any setting from it into %s\n' \
        "$backup_env_dir" "$backup_env" >&2
fi

# An installer that honored $XDG_CONFIG_HOME wrote the file there. No unit ever
# read it (see above), so on a host with XDG_CONFIG_HOME set to a non-default
# path every backup setting was configured and inert. Name it rather than
# deleting it: it may hold the only copy of a destination the operator set.
if [ -n "${XDG_CONFIG_HOME:-}" ] && [ "$XDG_CONFIG_HOME" != "${HOME:-}/.config" ]; then
    xdg_backup_env="$XDG_CONFIG_HOME/clanker/backup.env"
    if [ -e "$xdg_backup_env" ]; then
        printf 'warning: %s is not read by any unit or by clanker doctor; move any setting from it into %s\n' \
            "$xdg_backup_env" "$backup_env" >&2
    fi
fi
if [ "$have_systemd" -eq 1 ]; then
    systemctl --user daemon-reload
    systemctl --user enable --now clanker-state-backup.timer
    systemctl --user enable --now clanker-state-verify.timer
elif command -v launchctl >/dev/null 2>&1; then
    # No systemd, but launchd (macOS, a claimed platform): the old installer
    # stopped at "schedule them yourself", so a Mac install linked the
    # launchers and never ran a backup until the operator hand-wrote a
    # plist. The templates under scripts/launchd/ carry __USER_BIN__ and
    # __HOME__ placeholders because a plist holds no variables; the
    # generated copy in ~/Library/LaunchAgents is the operator's to edit,
    # and a re-run rewrites it from the template, like the systemd override
    # units above the XDG_BIN_HOME branch writes through real files.
    launch_agents="${HOME:?set HOME}/Library/LaunchAgents"
    mkdir -p "$launch_agents"
    for plist in com.clanker.state-backup com.clanker.state-verify; do
        sed -e "s|__USER_BIN__|$user_bin|g" -e "s|__HOME__|${HOME}|g" \
            "$script_dir/launchd/$plist.plist" > "$launch_agents/.$plist.tmp"
        mv -- "$launch_agents/.$plist.tmp" "$launch_agents/$plist.plist"
        # unload first so a re-run converges instead of failing on an
        # already-loaded label; `-w` keeps the label's disabled state from
        # silently persisting across the reload (launchctl load honours it).
        launchctl unload -w "$launch_agents/$plist.plist" 2>/dev/null || true
        launchctl load -w "$launch_agents/$plist.plist"
    done
else
    cat >&2 <<'EOF'
install-state-backup: no systemctl and no launchctl on PATH, so the backup
timer and the weekly restore drill were NOT scheduled. The launchers are in
place and `clanker-state-backup` / `clanker-state-verify` run by hand;
schedule them yourself (cron, or a systemd user manager inside a Linux VM).
EOF
fi
