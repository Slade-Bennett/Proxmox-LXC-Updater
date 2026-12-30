#!/bin/bash

# =============================================================================
# LXC Container Update Script
# Automatically updates all Proxmox LXC containers, detecting apt, dnf, or
# yum per-container at runtime
# =============================================================================

set -uo pipefail

VERSION="2.1"

# cron only searches /usr/bin and /bin, but Proxmox keeps pct in /usr/sbin
export PATH="$PATH:/usr/sbin:/sbin"

# -----------------------------------------------------------------------------
# Configuration (override via environment variables)
# -----------------------------------------------------------------------------

LOGDIR="${LXC_UPDATE_LOGDIR:-/var/log/lxc-update}"
LOCKFILE="${LXC_UPDATE_LOCKFILE:-/tmp/lxc-update.lock}"
EXCLUDE_FILE="${LXC_UPDATE_EXCLUDE_FILE:-/etc/lxc-update/exclude.list}"
LOG_RETENTION_DAYS="${LXC_UPDATE_LOG_RETENTION_DAYS:-30}"
CONTAINER_TIMEOUT="${LXC_UPDATE_CONTAINER_TIMEOUT:-600}" # seconds, per package manager step
SHUTDOWN_TIMEOUT="${LXC_UPDATE_SHUTDOWN_TIMEOUT:-60}"    # seconds to allow for a clean shutdown
RETRY_DELAY="${LXC_UPDATE_RETRY_DELAY:-10}"              # seconds between tries on a just-started container
SNAPSHOT_KEEP="${LXC_UPDATE_SNAPSHOT_KEEP:-2}"           # snapshots to keep per container, 0 = don't take any

SNAPSHOT_PREFIX="lxc-update"

# -----------------------------------------------------------------------------
# Colors
# -----------------------------------------------------------------------------

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# No color codes when the output goes to a file or another program
[[ -t 1 ]] || RED='' GREEN='' YELLOW='' BLUE='' NC=''

# -----------------------------------------------------------------------------
# CLI Arguments
# -----------------------------------------------------------------------------

DRY_RUN=false
declare -a TARGET_CONTAINERS=()

usage() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  -c, --container <CTID>  Update only this container. Repeatable or comma-separated"
    echo "                          (e.g. -c 100,105 or -c 100 -c 105). Bypasses the exclude list,"
    echo "                          since an explicit target is an explicit request."
    echo "  -n, --dry-run           Show what would happen without starting/stopping containers"
    echo "                          or updating packages."
    echo "      --no-snapshot       Don't take a snapshot before updating."
    echo "  -V, --version           Show the version."
    echo "  -h, --help              Show this help message."
    echo ""
    echo "Package manager (apt, dnf, or yum) is auto-detected per container - no"
    echo "configuration needed."
    echo ""
    echo "Environment variable overrides (mainly useful for testing):"
    echo "  LXC_UPDATE_LOGDIR               Default: /var/log/lxc-update"
    echo "  LXC_UPDATE_LOCKFILE             Default: /tmp/lxc-update.lock"
    echo "  LXC_UPDATE_EXCLUDE_FILE         Default: /etc/lxc-update/exclude.list"
    echo "  LXC_UPDATE_LOG_RETENTION_DAYS   Default: 30"
    echo "  LXC_UPDATE_CONTAINER_TIMEOUT    Default: 600 (seconds per package manager step)"
    echo "  LXC_UPDATE_SHUTDOWN_TIMEOUT     Default: 60 (seconds before a shutdown is forced)"
    echo "  LXC_UPDATE_RETRY_DELAY          Default: 10 (seconds between tries after a start)"
    echo "  LXC_UPDATE_SNAPSHOT_KEEP        Default: 2 (per container, 0 = no snapshots)"
}

usage_error() {
    echo "Error: $1" >&2
    echo "" >&2
    usage >&2
    exit 2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -c|--container)
            [[ "${2:-}" =~ ^[0-9]+(,[0-9]+)*$ ]] || usage_error "$1 needs a container ID, such as 100 or 100,105"
            IFS=',' read -ra _ctids <<< "$2"
            TARGET_CONTAINERS+=("${_ctids[@]}")
            shift 2
            ;;
        -n|--dry-run)
            DRY_RUN=true
            shift
            ;;
        --no-snapshot)
            SNAPSHOT_KEEP=0
            shift
            ;;
        -V|--version)
            echo "lxc-update $VERSION"
            exit 0
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage_error "Unknown option: $1"
            ;;
    esac
done

[[ "$SNAPSHOT_KEEP" =~ ^[0-9]+$ ]] || usage_error "LXC_UPDATE_SNAPSHOT_KEEP must be a whole number"

# -----------------------------------------------------------------------------
# Helper Functions
# -----------------------------------------------------------------------------

# Colored on screen, plain text in the log file
log() {
    echo -e "$1$2${NC}"
    echo "$2" >> "$LOGFILE"
}
log_info()    { log "$BLUE" "$1"; }
log_success() { log "$GREEN" "$1"; }
log_warn()    { log "$YELLOW" "$1"; }
log_error()   { log "$RED" "$1"; }

wait_for_container() {
    local ctid=$1
    local max_attempts=10
    for ((i=1; i<=max_attempts; i++)); do
        pct exec "$ctid" -- true </dev/null &>/dev/null && return 0
        sleep 1
    done
    return 1
}

# Detect which package manager is available inside a container. Checked by
# what's actually present (via `command -v`) rather than inferred from an
# OS name/ID, so it stays correct even if a container's OS ever changes.
# dnf is checked before yum since RHEL8+/Fedora/Rocky/Alma often keep a yum
# shim around for compatibility after migrating to dnf.
# `command` is built into the shell and `pct exec` doesn't start one, so it has
# to go through `sh -c`. Without that, Debian and Ubuntu are never detected.
has_command() {
    pct exec "$1" -- sh -c "command -v $2" </dev/null &>/dev/null
}

detect_pkg_mgr() {
    local ctid=$1
    if has_command "$ctid" dnf; then
        echo dnf
    elif has_command "$ctid" yum; then
        echo yum
    elif has_command "$ctid" apt-get; then
        echo apt
    else
        echo unknown
    fi
}

is_template() {
    pct config "$1" 2>/dev/null | grep -q '^template: 1'
}

# Clean shutdown, forced only if the container doesn't stop in time.
stop_container() {
    pct shutdown "$1" --timeout "$SHUTDOWN_TIMEOUT" --forceStop 1 >> "$LOGFILE" 2>&1 ||
        log_warn "Could not shut down container $1 again - check whether it is still running"
}

# Names of the snapshots this script took of a container, oldest first.
own_snapshots() {
    pct listsnapshot "$1" 2>/dev/null |
        sed -nE "s/^[[:space:]]*\`->[[:space:]]+(${SNAPSHOT_PREFIX}-[0-9]{8}-[0-9]{6})[[:space:]].*/\1/p" |
        sort
}

# Takes a snapshot to roll back to, then removes this script's older ones.
# Returns 1 only if a snapshot should have worked but didn't.
snapshot_container() {
    local ctid=$1 name out old
    [[ "$SNAPSHOT_KEEP" -eq 0 ]] && return 0

    name="${SNAPSHOT_PREFIX}-$(date +%Y%m%d-%H%M%S)"
    if ! out=$(pct snapshot "$ctid" "$name" --description "Before package updates" 2>&1); then
        echo "$out" >> "$LOGFILE"
        if [[ "$out" == *"snapshot feature is not available"* ]]; then
            log_warn "No snapshot of $ctid (its storage or a bind mount doesn't support them) - updating anyway"
            return 0
        fi
        return 1
    fi
    log_info "Snapshot of $ctid taken: $name"

    while read -r old; do
        [[ -n "$old" ]] || continue
        pct delsnapshot "$ctid" "$old" </dev/null >> "$LOGFILE" 2>&1 ||
            log_warn "Could not remove old snapshot $old of $ctid"
    done < <(own_snapshots "$ctid" | head -n -"$SNAPSHOT_KEEP")
    return 0
}

# Runs a single command inside a container, bounded by a timeout so one
# hung container can't block the whole run. No stdin, so that nothing inside
# can wait for an answer or change the settings of the terminal.
run_in_container() {
    local ctid=$1
    shift
    timeout "$CONTAINER_TIMEOUT" pct exec "$ctid" -- "$@" </dev/null
}

# For the first step that needs the network. A container that was only just
# started may not have an address yet, so it gets a few tries.
run_with_retry() {
    local ctid=$1 try rc=1
    local tries=1
    [[ "$WAS_STOPPED" == true ]] && tries=3
    for ((try=1; try<=tries; try++)); do
        run_in_container "$@"
        rc=$?
        # 124 = timed out, trying again would only wait that long again
        [[ "$rc" -eq 0 || "$rc" -eq 124 ]] && break
        [[ "$try" -lt "$tries" ]] && sleep "$RETRY_DELAY"
    done
    return "$rc"
}

# Refresh + upgrade + cleanup for a container, dispatched by package manager.
# Sets UPDATE_FAIL_STAGE so the caller can log which step failed.
# Returns: 0 success, 1 fatal failure (update/upgrade), 2 cleanup-only failure
# (autoremove) which is logged as a warning but not treated as an overall
# failure, matching the original apt-only behavior.
UPDATE_FAIL_STAGE=""

update_container_packages() {
    local ctid=$1
    local pkg_mgr=$2

    case "$pkg_mgr" in
        apt)
            # Without Error-Mode=any, apt-get reports success even when it
            # couldn't reach a single server. Older versions ignore it.
            if ! run_with_retry "$ctid" env DEBIAN_FRONTEND=noninteractive \
                apt-get update -qq -o APT::Update::Error-Mode=any; then
                UPDATE_FAIL_STAGE="update"
                return 1
            fi
            if ! run_in_container "$ctid" env DEBIAN_FRONTEND=noninteractive \
                apt-get upgrade -y -qq -o Dpkg::Options::="--force-confold"; then
                UPDATE_FAIL_STAGE="upgrade"
                return 1
            fi
            if ! run_in_container "$ctid" env DEBIAN_FRONTEND=noninteractive \
                apt-get autoremove -y -qq -o Dpkg::Options::="--force-confold"; then
                UPDATE_FAIL_STAGE="autoremove"
                return 2
            fi
            ;;
        dnf)
            # dnf refreshes metadata and upgrades in one step - no separate
            # "update" phase like apt has. --refresh stops it from trusting
            # old metadata when the servers can't be reached.
            if ! run_with_retry "$ctid" dnf upgrade --refresh -y -q; then
                UPDATE_FAIL_STAGE="upgrade"
                return 1
            fi
            if ! run_in_container "$ctid" dnf autoremove -y -q; then
                UPDATE_FAIL_STAGE="autoremove"
                return 2
            fi
            ;;
        yum)
            if ! run_with_retry "$ctid" yum update -y -q; then
                UPDATE_FAIL_STAGE="update"
                return 1
            fi
            # autoremove may not exist on older yum (RHEL7-era) - treated the
            # same as apt's cleanup step: non-fatal if it fails.
            if ! run_in_container "$ctid" yum autoremove -y -q; then
                UPDATE_FAIL_STAGE="autoremove"
                return 2
            fi
            ;;
        *)
            UPDATE_FAIL_STAGE="detect"
            return 1
            ;;
    esac

    return 0
}

# -----------------------------------------------------------------------------
# Initialization
# -----------------------------------------------------------------------------

# Create log directory and set up log file
if ! mkdir -p "$LOGDIR" || [[ ! -w "$LOGDIR" ]]; then
    echo "Error: Can't write to the log directory $LOGDIR - run this as root." >&2
    exit 1
fi
LOGFILE="$LOGDIR/$(date +%F).log"

# Clean up old logs
find "$LOGDIR" -name "*.log" -mtime +"$LOG_RETENTION_DAYS" -delete 2>/dev/null

# Load exclude list from file (one CTID per line, # for comments)
# Membership is checked as a space-padded substring glob match, e.g.
# " 100 105 " == *" 100 "* — treats CTID as a literal string, not a pattern.
EXCLUDE_LIST=""
if [[ -f "$EXCLUDE_FILE" ]]; then
    EXCLUDE_LIST=$(grep -v '^#' "$EXCLUDE_FILE" | grep -v '^$' | tr '\n' ' ')
fi

# Acquire exclusive lock (prevents concurrent runs)
exec 200>"$LOCKFILE"
if ! flock -n 200; then
    echo -e "${YELLOW}Update already in progress.${NC}"
    exit 1
fi

# -----------------------------------------------------------------------------
# Pre-flight Checks
# -----------------------------------------------------------------------------

if ! command -v pct &>/dev/null; then
    log_error "Can't find pct - this has to run on a Proxmox VE host."
    exit 1
fi

if ! ping -c1 -W2 8.8.8.8 &>/dev/null; then
    log_error "No internet connection."
    exit 1
fi

# -----------------------------------------------------------------------------
# Main Update Loop
# -----------------------------------------------------------------------------

if [[ "$DRY_RUN" == true ]]; then
    log_warn "Dry run - no containers will actually be started, stopped, or updated."
fi

log_info "Starting LXC updates: $(date)"

if [[ ${#TARGET_CONTAINERS[@]} -gt 0 ]]; then
    CTIDS="${TARGET_CONTAINERS[*]}"
    log_info "Targeting explicitly requested container(s): $CTIDS (exclude list ignored)"
else
    if ! CTIDS=$(pct list 2>> "$LOGFILE" | awk 'NR>1 {print $1}'); then
        log_error "Could not get the list of containers from pct (details in $LOGFILE)"
        exit 1
    fi
fi

SUCCESS=0
FAILED=0
SKIPPED=0

for CTID in $CTIDS; do
    # Exclude list only applies when no explicit -c/--container targets were given
    if [[ ${#TARGET_CONTAINERS[@]} -eq 0 ]] && [[ " $EXCLUDE_LIST " == *" $CTID "* ]]; then
        log_warn "Skipping container $CTID (excluded)"
        ((SKIPPED++))
        continue
    fi

    if is_template "$CTID"; then
        log_warn "Skipping container $CTID (template)"
        ((SKIPPED++))
        continue
    fi

    echo ""
    log_info "Updating container $CTID..."

    if [[ "$DRY_RUN" == true ]]; then
        log_info "[DRY RUN] Would start (if stopped), detect package manager, snapshot (if enabled and supported), update/upgrade/autoremove, then restore original state for $CTID"
        ((SUCCESS++))
        continue
    fi

    # Start container if stopped
    WAS_STOPPED=false
    if ! pct status "$CTID" | grep -q running; then
        pct start "$CTID" >> "$LOGFILE" 2>&1
        WAS_STOPPED=true

        if ! wait_for_container "$CTID"; then
            log_error "Container $CTID failed to start"
            ((FAILED++))
            # Restore state even on a failed start attempt - pct start may have
            # partially succeeded even though the readiness check timed out.
            pct status "$CTID" 2>/dev/null | grep -q running && stop_container "$CTID"
            continue
        fi
    fi

    # Detect package manager (apt, dnf, or yum) present in this container
    PKG_MGR=$(detect_pkg_mgr "$CTID")
    if [[ "$PKG_MGR" == "unknown" ]]; then
        log_error "Could not detect a supported package manager on $CTID (looked for dnf, yum, apt-get)"
        ((FAILED++))
        [[ "$WAS_STOPPED" == true ]] && stop_container "$CTID"
        continue
    fi

    if ! snapshot_container "$CTID"; then
        log_error "Could not take a snapshot of $CTID, so it was not updated (details in $LOGFILE)"
        ((FAILED++))
        [[ "$WAS_STOPPED" == true ]] && stop_container "$CTID"
        continue
    fi

    update_container_packages "$CTID" "$PKG_MGR" &>> "$LOGFILE"
    RESULT=$?

    if [[ "$RESULT" -eq 1 ]]; then
        log_error "Failed package $UPDATE_FAIL_STAGE on $CTID ($PKG_MGR)"
        ((FAILED++))
        [[ "$WAS_STOPPED" == true ]] && stop_container "$CTID"
        continue
    elif [[ "$RESULT" -eq 2 ]]; then
        log_warn "Package $UPDATE_FAIL_STAGE failed on $CTID ($PKG_MGR) - update/upgrade still succeeded"
    fi

    log_success "Finished container $CTID ($PKG_MGR)"
    ((SUCCESS++))

    # Restore original state
    if [[ "$WAS_STOPPED" == true ]]; then
        stop_container "$CTID"
    fi
done

# -----------------------------------------------------------------------------
# Summary
# -----------------------------------------------------------------------------

echo ""
log_success "Update complete: $(date)"
log_info "Results: $SUCCESS succeeded, $FAILED failed, $SKIPPED skipped"

[[ "$FAILED" -eq 0 ]]
