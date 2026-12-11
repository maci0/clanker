#!/usr/bin/env bash
# Restore verification drill for clanker state backups.
#
# A backup that has never been restored is a hypothesis, not a backup. This
# script proves a snapshot can actually be copied back out: it restores one
# snapshot's entries into a scratch directory (never touching the live store
# or the snapshot itself), compares the copies byte-for-byte against the
# snapshot, and reports how long the restore took. Run it as a periodic drill
# and before every incident-time restore.
#
# Three failures are reported, and all three are ones a job exit code alone
# cannot catch: a restore that does not match, a database that copies over
# intact but does not load, and a snapshot set that stopped being written
# (a drill that restores a three-month-old snapshot perfectly still says
# "ok", so freshness is checked whenever the newest snapshot is the subject).
#
# Usage:
#   ./scripts/verify-backup.sh                # verify the newest snapshot
#   ./scripts/verify-backup.sh <snapshot_dir> # verify a specific snapshot
#
# Exit 0: every entry restored, matches the snapshot, the restored SQLite
# databases load, and (for the newest snapshot) the backup is fresh.
# Exit 1: no snapshot to verify, a restore/compare mismatch, a database that
# copies over intact but does not load, a stale `latest`, or a mirror that
# stopped following the local root.
#
# Restore time is measured so RTO stops being an unknown: a snapshot that
# takes N seconds to copy out is the lower bound on a real restore of the
# same size. The drill copies every entry the snapshot holds -- the entry set
# is derived from the snapshot itself, not restated here, so an entry the
# backup starts writing is drilled the day it starts. `staging/` and `*.lock`
# are absent by design (see backup-state.sh).
set -euo pipefail
# Snapshot order is content: `find | sort` below names the order the
# restore and verify halves walk, and an ambient locale reorders paths
# with case/punctuation differently per machine. Pin byte order here
# (and in the matching verify half) so backup and verify agree.
export LC_ALL=C

# A launchd job has no EnvironmentFile= (that is systemd), so the plist
# names `~/.config/clanker/backup.env` in CLANKER_BACKUP_ENV_FILE and both
# scripts read it themselves: KEY=value lines only, the same restricted
# syntax doctor.zig parses (`envFileLookup`), so a line this file cannot
# read the same way is skipped rather than executed. Unset under systemd,
# where EnvironmentFile= already exported them. See backup-state.sh.
if [ -n "${CLANKER_BACKUP_ENV_FILE:-}" ] && [ -f "$CLANKER_BACKUP_ENV_FILE" ]; then
    while IFS= read -r env_line || [ -n "$env_line" ]; do
        case "$env_line" in
            ''|'#'*) continue ;;
            *=*) ;;
            *) continue ;;
        esac
        env_key=${env_line%%=*}
        env_val=${env_line#*=}
        case "$env_key" in
            *[!A-Z0-9_]*) continue ;;
        esac
        case "$env_val" in
            \"*\") env_val=${env_val#\"}; env_val=${env_val%\"} ;;
            \'*\') env_val=${env_val#\'}; env_val=${env_val%\'} ;;
        esac
        export "$env_key=$env_val"
    done < "$CLANKER_BACKUP_ENV_FILE"
    unset env_line env_key env_val
fi

# rsync is required, not optional, and for the same reason
# backup-state.sh says so: the drill's whole restore is one rsync out of the
# snapshot, so a host without one reported the drill's own failure modes (a
# nonzero exit, a "missing entry" count) for what is really a missing
# dependency. Checked before anything is staged, so the operator reads the
# reason rather than a restore that stopped halfway. `sqlite3` further down is
# gated separately and degrades to a note instead: the drill still restores
# and compares bytes without it.
command -v rsync >/dev/null 2>&1 || {
    printf '%s\n' \
        "verify-backup: rsync is required and was not found on PATH" \
        "The restore drill copies each snapshot entry out with rsync; it" \
        "cannot run without one. Install it (Debian/Ubuntu: apt install rsync;" \
        "macOS: brew install rsync) and re-run. See scripts/README.md." >&2
    exit 1
}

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
repo_root=$(dirname -- "$script_dir")
state_root=$(resolve_path "$repo_root/state")
backup_root="${CLANKER_BACKUP_ROOT:-$(dirname -- "$state_root")/backups}"

snapshot="${1:-}"
verify_newest=1
if [ -n "$snapshot" ]; then
    verify_newest=0
    # Naming `latest` explicitly still names the newest snapshot, so it is
    # not a deliberately chosen older one: freshness applies. Only the
    # `latest` spelling counts; naming the snapshot directory itself is a
    # deliberate choice even when `latest` points at it.
    case "$snapshot" in
        */latest|latest) verify_newest=1 ;;
    esac
else
    snapshot="$backup_root/latest"
    if [ ! -e "$snapshot" ]; then
        printf 'error: no %s/latest: no snapshot has ever been promoted\n' "$backup_root" >&2
        printf 'the backup has not run (or has always failed) -- see docs/runbooks/state-backups-not-running.md\n' >&2
        exit 1
    fi
fi

[ -d "$snapshot" ] || {
    printf 'error: %s is not a snapshot directory\n' "$snapshot" >&2
    exit 1
}
snapshot=$(resolve_path "$snapshot")

# Every top-level directory the snapshot holds is the entry set, derived from
# the snapshot rather than spelled out here. A literal list in the drill is a
# second copy of the backup's entry list, and the two drift: an entry
# `backup-state.sh` started writing was then copied by nobody and compared by
# nobody, so a `home-config/` that existed in every snapshot still restored
# unchecked and a corrupt copy of it passed the weekly drill green. `state` is
# the only entry a snapshot cannot be a backup without, so it is required and
# the rest are whatever the backup actually wrote.
if [ ! -d "$snapshot/state" ]; then
    printf 'error: %s holds no state/ entry: this is not a clanker snapshot\n' "$snapshot" >&2
    exit 1
fi
entries=""
for dir in "$snapshot"/*/; do
    [ -d "$dir" ] || continue
    name=${dir%/}
    entries="$entries ${name##*/}"
done
entries=${entries# }

# A drill proves the snapshots it can reach restore; it cannot tell that the
# backup stopped running. A perfect restore of a month-old snapshot is still
# an RPO the incident would eat, so when the subject is the newest snapshot
# (no argument, or an argument that is `latest`) its age is a failure in its
# own right. `stat -c` is GNU, `stat -f` is BSD; either answers with seconds.
# A drill of a deliberately chosen older snapshot skips the check -- that age
# is the point of picking it.
mtime_epoch() {
    stat -c %Y -- "$1" 2>/dev/null || stat -f %m -- "$1" 2>/dev/null
}
humanize_age() {
    local secs=$1
    if [ "$secs" -ge 86400 ]; then printf '%sd' "$((secs / 86400))"
    elif [ "$secs" -ge 3600 ]; then printf '%dh' "$((secs / 3600))"
    else printf '%dm' "$((secs / 60))"
    fi
}
check_freshness() {
    local max_age=$1
    case "$max_age" in
        ''|*[!0-9]*)
            printf 'warning: CLANKER_BACKUP_MAX_AGE_SECONDS=%s is not a second count; skipping the staleness check\n' \
                "$max_age" >&2
            return 0
            ;;
    esac
    local created age
    # `|| created=""` plus the numeric case below, both load-bearing: `stat -c`
    # is GNU and `stat -f` is BSD, and on a system with neither the last
    # substitution fails non-zero while carrying its own stderr text on stdout.
    # `set -e` does not stop on a failing *command substitution* inside an
    # assignment, so the unvalidated string went straight into `$(( ... ))` and
    # the drill died of an arithmetic error instead of reaching the warning.
    created=$(mtime_epoch "$snapshot") || created=""
    case "$created" in
        ''|*[!0-9]*)
            printf 'warning: cannot read the age of %s; staleness unchecked\n' "$snapshot" >&2
            return 0
            ;;
    esac
    age=$(($(date +%s) - created))
    [ "$age" -lt 0 ] && age=0
    printf 'newest snapshot %s is %s old (bound %ss)\n' \
        "$(basename -- "$snapshot")" "$(humanize_age "$age")" "$max_age"
    if [ "$age" -gt "$max_age" ]; then
        printf 'error: the newest snapshot is %s old, past the %ss bound: backups are not running (or the store stopped changing)\n' \
            "$(humanize_age "$age")" "$max_age" >&2
        printf 'fix the backup before trusting any restore -- see docs/runbooks/state-backups-not-running.md\n' >&2
        return 1
    fi
}
# Four missed 30-minute timer intervals. Exceeding it means no run has
# promoted a snapshot for hours, which the timer being `active` never says.
# The value the RPO actually promises is 30 minutes; four intervals of slack
# covers a laptop asleep across a couple of them.
if [ "$verify_newest" = 1 ]; then
    check_freshness "${CLANKER_BACKUP_MAX_AGE_SECONDS:-7200}" || exit 1
fi

# The restore copies a whole store, which is gigabytes on a real install.
# $TMPDIR is /tmp on a stock Linux box, and /tmp is a tmpfs there, so the copy
# lands in RAM and takes the machine down before it can report on the backup
# it was proving. Stage it beside the store instead: the same volume the
# snapshot came off, on a real disk, outside the checkout (a restore-in-place
# inside the tree would look like one to the backup script's own refusal).
# CLANKER_VERIFY_SCRATCH_DIR overrides it; a caller who genuinely has a large
# tmpfs can say so.
scratch_parent=${CLANKER_VERIFY_SCRATCH_DIR:-$(dirname -- "$state_root")/restore-verify}
mkdir -p -- "$scratch_parent"
scratch=$(mktemp -d "${scratch_parent}/clanker-restore-verify.XXXXXXXXXX")
# The EXIT trap alone never runs on the signal this drill is most likely to be
# killed with: `clanker-state-verify.service` sets TimeoutStartSec=2h, and
# systemd's answer to exceeding it is SIGTERM, and a shell's EXIT trap does not
# fire for a signal it has no handler for. The copy is store-sized, so every
# drill the timer cut off left a full second copy of `state/` beside the store
# and nothing else ever reclaimed it -- the backup script sweeps its own stale
# staging directories, this script had no equivalent. Trap the same signals the
# unit can send, so a drill cut off mid-restore still cleans up after itself.
cleanup_scratch() { rm -rf -- "$scratch"; }
trap cleanup_scratch EXIT
# `exit` from the handler, not a re-raise, and each signal reports its own
# status: 128+signal is the convention, so TERM (15) is 143 and INT (2) is
# 130, and the timer's journal then records which signal cut the drill off
# rather than one number for all three. The reason for not re-raising is the
# same in both handlers: a re-raise of the signal the shell is already handling
# does not terminate it, because the default disposition is not reapplied,
# which left the drill running past the unit's timeout.
trap 'cleanup_scratch; exit 143' TERM
trap 'cleanup_scratch; exit 130' INT
trap 'cleanup_scratch; exit 129' HUP

# Read before the sweep, not after its definition, because the sweep reads it:
# it is input, and an arithmetic expansion on a non-numeric string is not an
# assignment error under `set -e`, so an unvalidated bound does not fail the
# drill either -- it skips the sweep, which is the one outcome the sweep exists
# to prevent. Warn and fall back to the default.
drill_stale_hours=${CLANKER_VERIFY_SCRATCH_STALE_HOURS:-48}
case "$drill_stale_hours" in
    ''|*[!0-9]*)
        printf 'warning: CLANKER_VERIFY_SCRATCH_STALE_HOURS=%s is not an hour count; using the default\n' \
            "$drill_stale_hours" >&2
        drill_stale_hours=48
        ;;
esac

# Leftovers from a drill this trap could not clean up (one that predates it, or
# one SIGKILLed outright) are a full copy of the store each, and nothing else
# reclaims them. Sweep any old enough that no live drill can still be writing
# into one: this run's own scratch was created seconds ago, and a drill that
# takes hours does not take days. The same age-bound reason, and the same
# `stat -c`/`stat -f` split, the backup script uses for its staging sweep --
# `mtime_epoch` above is that helper, so the two sweeps cannot spell it
# differently.
sweep_stale_scratch() {
    local dir mtime cutoff
    # 0 keeps every copy, as CLANKER_BACKUP_RETENTION_DAYS=0 keeps every
    # snapshot. It has to be the skip rather than a bound of zero seconds: a
    # copy created a second ago is then older than the cutoff, and the sweep
    # would delete a live drill's staging tree out from under it.
    if [ "$drill_stale_hours" = 0 ]; then
        return 0
    fi
    cutoff=$(( $(date +%s) - drill_stale_hours * 3600 ))
    for dir in "$scratch_parent"/clanker-restore-verify.*; do
        [ -d "$dir" ] || continue
        [ "$dir" != "$scratch" ] || continue
        mtime=$(mtime_epoch "$dir") || mtime=""
        case "$mtime" in
            ''|*[!0-9]*) continue ;;
        esac
        [ "$mtime" -lt "$cutoff" ] || continue
        rm -rf -- "$dir"
        printf 'pruned stale drill copy %s\n' "${dir##*/}" >&2
    done
}
sweep_stale_scratch

start=$(date +%s)
kib=0
for entry in $entries; do
    rsync -a "$snapshot/$entry/" "$scratch/$entry/"
done
elapsed=$(($(date +%s) - start))

for entry in $entries; do
    if ! diff -rq "$snapshot/$entry" "$scratch/$entry" >/dev/null; then
        printf 'FAIL: restored %s/ differs from the snapshot -- do not restore from %s\n' "$entry" "$snapshot" >&2
        exit 1
    fi
    # `du -sb` is GNU-only; BSD du answers 0 bytes silently there, which
    # would print "0 bytes" for a multi-gigabyte store. `-sk` is in both.
    size=$(du -sk "$snapshot/$entry" 2>/dev/null | cut -f1)
    [ -n "$size" ] && kib=$((kib + size))
done

# Byte-for-byte equality with the snapshot only proves the copy was faithful.
# What an incident needs is a database the restored tree can actually open, so
# the restored copies (not the snapshot's) are the ones checked: a snapshot
# whose wal was never checkpointed can diff clean and still fail to load. Every
# database in the restored store is opened, the replicated peer conversations
# (`state/mesh/<owner>/sessions/`) included. The derived search index is
# reported rather than fatal for the reason `backup-state.sh` gives: it
# rebuilds from the session databases and is read fail-open, so it is not a
# reason to declare the rest of the store unrestorable.
command -v sqlite3 >/dev/null 2>&1 || {
    printf 'note: sqlite3 not found; the restored session databases were not opened\n' >&2
    printf 'ok: %s restored %s entries (%s KiB) in %ss and matches the snapshot\n' \
        "$(basename -- "$snapshot")" "${entries// /,}" "$kib" "$elapsed"
    exit 0
}
check_restored_dbs() {
    local db rel result
    while IFS= read -r db; do
        [ -n "$db" ] || continue
        rel=${db#"$scratch/"}
        if result=$(sqlite3 -- "$db" "PRAGMA quick_check;" 2>&1) && [ "$result" = "ok" ]; then
            continue
        fi
        case "$rel" in
            state/session_fts.db)
                printf 'warning: restored %s does not load (%s); the search index is derived and rebuilds itself\n' \
                    "$rel" "${result:-sqlite3 failed}" >&2
                ;;
            *)
                printf 'FAIL: restored %s does not load (%s) -- the snapshot is readable but not restorable\n' \
                    "$rel" "${result:-sqlite3 failed}" >&2
                return 1
                ;;
        esac
    done < <(find "$scratch/state" -type f -name '*.db' 2>/dev/null | sort)
}
check_restored_dbs || exit 1

printf 'ok: %s restored %s entries (%s KiB) in %ss, matches the snapshot, and its databases load\n' \
    "$(basename -- "$snapshot")" "${entries// /,}" "$kib" "$elapsed"

# Second failure domain. The mirror is written by backup-state.sh and fails
# that run loudly, but only for the run that failed: nothing re-asserts it, so
# a mirror that stopped (destination unmounted, credentials expired) leaves a
# stale second copy that still looks healthy. Only checkable when the
# destination is a path on this host; a `user@host:/vol/...` destination has no
# local directory to read, so the drill says so instead of claiming a pass.
#
# A readable destination holding no `latest` is a failure, not a warning: the
# operator configured a second failure domain, that domain holds nothing, and
# the whole point of it is the disaster the local copy does not survive. The
# header above already promises exit 1 for "a mirror that stopped following the
# local root"; the check used to warn, so a drill ran green over an empty
# second copy and the promise held for no reason.
offsite_dest=${CLANKER_BACKUP_OFFSITE_DEST:-}
if [ -n "$offsite_dest" ] && [ -d "$offsite_dest" ] && [ ! -e "$offsite_dest/latest" ]; then
    printf 'error: off-site mirror %s holds no latest: the second failure domain is empty or stale\n' \
        "$offsite_dest" >&2
    printf 'the local snapshot restored cleanly, so a failure here is the mirror, not the store\n' >&2
    exit 1
elif [ -n "$offsite_dest" ] && [ ! -d "$offsite_dest" ]; then
    printf 'note: off-site mirror %s is not readable from this host; mirror freshness unchecked\n' \
        "$offsite_dest" >&2
elif [ -n "$offsite_dest" ] && [ -d "$offsite_dest" ]; then
    # Presence of `latest` is not freshness: a mirror that stopped following
    # the local root keeps its old `latest` and passes the check above
    # forever, which is the stopped-mirror failure this section exists to
    # catch. The mirror's `latest` must be at least as fresh as the local
    # snapshot this drill just proved, compared by mtime (the same
    # `mtime_epoch` spelling the staleness check above uses). When the
    # drill subject is an explicitly chosen older snapshot, the local
    # snapshot's age is the point of picking it, so the comparison is
    # skipped -- the mirror is expected to be ahead of it.
    if [ "$verify_newest" = 1 ]; then
        # `latest` is a symlink on both sides, and a plain stat reads the
        # link's own mtime (when the link was last repointed), not the
        # snapshot it names: a mirror that stopped following the local root
        # keeps an old link whose mtime advances only when something
        # repoints it, so the comparison reads fresh forever. Follow the
        # link (-L both spellings: GNU `stat -c` and BSD `stat -f` agree on
        # it), so the age compared is the snapshot's, like `check_freshness`
        # reads through its symlink the same way `snapshot` was resolved.
        mirror_mtime=$(stat -Lc %Y -- "$offsite_dest/latest" 2>/dev/null || stat -Lf %m -- "$offsite_dest/latest" 2>/dev/null) || mirror_mtime=""
        local_mtime=$(stat -Lc %Y -- "$snapshot" 2>/dev/null || stat -Lf %m -- "$snapshot" 2>/dev/null) || local_mtime=""
        case "$mirror_mtime" in
            ''|*[!0-9]*)
                printf 'warning: cannot read the age of %s/latest; mirror freshness unchecked\n' \
                    "$offsite_dest" >&2
                ;;
            *)
                case "$local_mtime" in
                    ''|*[!0-9]*)
                        printf 'warning: cannot read the age of %s; mirror freshness unchecked\n' \
                            "$snapshot" >&2
                        ;;
                    *)
                        if [ "$mirror_mtime" -lt "$local_mtime" ]; then
                            # `age` is local to check_freshness, so the local
                            # snapshot's age is recomputed here from its mtime
                            # rather than read across the function boundary.
                            local_age=$(($(date +%s) - local_mtime))
                            [ "$local_age" -lt 0 ] && local_age=0
                            printf 'error: off-site mirror %s/latest (%s) is older than the local snapshot %s (%s): the second failure domain stopped following the local root\n' \
                                "$offsite_dest" "$(humanize_age "$(($(date +%s) - mirror_mtime))")" \
                                "$(basename -- "$snapshot")" "$(humanize_age "$local_age")" >&2
                            printf 'the local snapshot restored cleanly, so a failure here is the mirror, not the store\n' >&2
                            exit 1
                        fi
                        printf 'off-site mirror %s/latest is current with %s\n' \
                            "$offsite_dest" "$(basename -- "$snapshot")"
                        ;;
                esac
                ;;
        esac
    fi
fi
