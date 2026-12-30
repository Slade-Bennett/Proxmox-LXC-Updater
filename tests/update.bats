#!/usr/bin/env bats
# Tests for update.sh, run against a mocked `pct` and `ping` (tests/mocks/)
# so no real Proxmox host or containers are needed. Run with:
#   bats tests/

setup() {
    TEST_TMPDIR="$(mktemp -d)"
    export TEST_TMPDIR

    export LXC_UPDATE_LOGDIR="$TEST_TMPDIR/logs"
    export LXC_UPDATE_LOCKFILE="$TEST_TMPDIR/lock"
    export LXC_UPDATE_EXCLUDE_FILE="$TEST_TMPDIR/exclude.list"
    export MOCK_PCT_CALL_LOG="$TEST_TMPDIR/pct-calls.log"
    export LXC_UPDATE_RETRY_DELAY=0
    : > "$MOCK_PCT_CALL_LOG"

    unset MOCK_PCT_LIST MOCK_PCT_PKGMGR MOCK_PCT_FAIL_START MOCK_PCT_FAIL_UPDATE MOCK_PCT_FAIL_UPGRADE MOCK_PCT_FAIL_AUTOREMOVE
    unset MOCK_PCT_UP_TO_DATE MOCK_PCT_SLOW_UPGRADE MOCK_PCT_FAIL_FIRST_TRY MOCK_PCT_TEMPLATES MOCK_PCT_NO_SNAPSHOT MOCK_PCT_FAIL_SNAPSHOT MOCK_PCT_SNAPSHOTS MOCK_PCT_FAIL_LIST
    unset LXC_UPDATE_SNAPSHOT_KEEP

    # --schedule must never touch the real systemd or crontab
    export LXC_UPDATE_UNIT_DIR="$TEST_TMPDIR/units"
    export LXC_UPDATE_STAMP_DIR="$TEST_TMPDIR/timers"
    export LXC_UPDATE_INSTALL_PATH="$TEST_TMPDIR/lxc-update"
    export MOCK_SYSTEMCTL_DIR="$TEST_TMPDIR"
    unset MOCK_SYSTEMCTL_FAIL MOCK_CRONTAB
    mkdir -p "$LXC_UPDATE_UNIT_DIR"
    install -m 755 /dev/null "$LXC_UPDATE_INSTALL_PATH"
    TIMER="$LXC_UPDATE_UNIT_DIR/lxc-update.timer"
    SERVICE="$LXC_UPDATE_UNIT_DIR/lxc-update.service"

    export PATH="$BATS_TEST_DIRNAME/mocks:$PATH"
    SCRIPT="$BATS_TEST_DIRNAME/../update.sh"
}

# Bats ignores a failing `! grep` unless it's the last line of a test, so
# "this must not have been called" goes through here instead.
never_called() {
    if grep -qE "$1" "$MOCK_PCT_CALL_LOG"; then
        echo "should not have been called: $(grep -E "$1" "$MOCK_PCT_CALL_LOG")"
        return 1
    fi
}

teardown() {
    rm -rf "$TEST_TMPDIR"
}

@test "skips containers on the exclude list" {
    export MOCK_PCT_LIST="100:running 105:running"
    echo "105" > "$LXC_UPDATE_EXCLUDE_FILE"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Skipping container 105 (excluded)"* ]]
    [[ "$output" == *"1 succeeded, 0 failed, 1 skipped"* ]]
}

@test "updates a running container successfully" {
    export MOCK_PCT_LIST="100:running"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Finished container 100"* ]]
    [[ "$output" == *"1 succeeded, 0 failed, 0 skipped"* ]]
}

@test "starts a stopped container, updates it, and stops it again" {
    export MOCK_PCT_LIST="101:stopped"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q "^pct start 101$" "$MOCK_PCT_CALL_LOG"
    grep -q "^pct shutdown 101 " "$MOCK_PCT_CALL_LOG"
}

@test "failed apt-get update restores stopped state and is counted as failed" {
    export MOCK_PCT_LIST="102:stopped"
    export MOCK_PCT_FAIL_UPDATE="102"

    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Failed to check for updates on 102 (apt)"* ]]
    [[ "$output" == *"0 succeeded, 1 failed, 0 skipped"* ]]
    grep -q "^pct shutdown 102 " "$MOCK_PCT_CALL_LOG"
}

@test "container that never becomes ready is counted as failed" {
    export MOCK_PCT_LIST="103:stopped"
    export MOCK_PCT_FAIL_START="103"

    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Container 103 failed to start"* ]]
    never_called "^pct exec 103 -- env"
}

@test "failed autoremove logs a warning but still counts as succeeded" {
    export MOCK_PCT_LIST="106:running"
    export MOCK_PCT_FAIL_AUTOREMOVE="106"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Package autoremove failed on 106 (apt) - update/upgrade still succeeded"* ]]
    [[ "$output" == *"Finished container 106"* ]]
    [[ "$output" == *"1 succeeded, 0 failed, 0 skipped"* ]]
}

@test "dry run makes no start/stop/exec calls" {
    export MOCK_PCT_LIST="100:running 101:stopped"

    run "$SCRIPT" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"Dry run"* ]]
    never_called "^pct exec"
    never_called "^pct start"
    never_called "^pct snapshot"
}

@test "-c/--container targets a specific container and ignores the exclude list" {
    export MOCK_PCT_LIST="100:running 105:running"
    echo "105" > "$LXC_UPDATE_EXCLUDE_FILE"

    run "$SCRIPT" -c 105
    [ "$status" -eq 0 ]
    [[ "$output" == *"Finished container 105"* ]]
    [[ "$output" != *"Skipping container 105"* ]]
}

@test "-c accepts a comma-separated list of containers" {
    export MOCK_PCT_LIST="100:running 101:running 105:running"

    run "$SCRIPT" -c 100,105
    [ "$status" -eq 0 ]
    [[ "$output" == *"Finished container 100"* ]]
    [[ "$output" == *"Finished container 105"* ]]
    [[ "$output" != *"container 101"* ]]
}

@test "updates a dnf-based container successfully" {
    export MOCK_PCT_LIST="200:running"
    export MOCK_PCT_PKGMGR="200:dnf"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Finished container 200 (dnf)"* ]]
    [[ "$output" == *"1 succeeded, 0 failed, 0 skipped"* ]]
}

@test "updates a yum-based container successfully" {
    export MOCK_PCT_LIST="201:running"
    export MOCK_PCT_PKGMGR="201:yum"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Finished container 201 (yum)"* ]]
    [[ "$output" == *"1 succeeded, 0 failed, 0 skipped"* ]]
}

@test "failed dnf upgrade restores stopped state and is counted as failed" {
    export MOCK_PCT_LIST="202:stopped"
    export MOCK_PCT_PKGMGR="202:dnf"
    export MOCK_PCT_FAIL_UPGRADE="202"

    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Failed package upgrade on 202 (dnf)"* ]]
    [[ "$output" == *"0 succeeded, 1 failed, 0 skipped"* ]]
    grep -q "^pct shutdown 202 " "$MOCK_PCT_CALL_LOG"
}

@test "failed yum update restores stopped state and is counted as failed" {
    export MOCK_PCT_LIST="203:stopped"
    export MOCK_PCT_PKGMGR="203:yum"
    export MOCK_PCT_FAIL_UPDATE="203"

    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Failed to check for updates on 203 (yum)"* ]]
    [[ "$output" == *"0 succeeded, 1 failed, 0 skipped"* ]]
    grep -q "^pct shutdown 203 " "$MOCK_PCT_CALL_LOG"
}

@test "failed dnf autoremove logs a warning but still counts as succeeded" {
    export MOCK_PCT_LIST="204:running"
    export MOCK_PCT_PKGMGR="204:dnf"
    export MOCK_PCT_FAIL_AUTOREMOVE="204"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Package autoremove failed on 204 (dnf) - update/upgrade still succeeded"* ]]
    [[ "$output" == *"Finished container 204 (dnf)"* ]]
    [[ "$output" == *"1 succeeded, 0 failed, 0 skipped"* ]]
}

@test "container with no supported package manager is counted as failed" {
    export MOCK_PCT_LIST="205:running"
    export MOCK_PCT_PKGMGR="205:zypper"

    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Could not detect a supported package manager on 205"* ]]
    [[ "$output" == *"0 succeeded, 1 failed, 0 skipped"* ]]
}

@test "looks for package managers through a shell, since pct exec has none" {
    export MOCK_PCT_LIST="100:running"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Finished container 100 (apt)"* ]]
    grep -q "^pct exec 100 -- sh -c command -v apt-get$" "$MOCK_PCT_CALL_LOG"
}

@test "asks apt to fail when its servers can't be reached" {
    export MOCK_PCT_LIST="100:running"

    run "$SCRIPT"
    grep -q "apt-get update .*APT::Update::Error-Mode=any" "$MOCK_PCT_CALL_LOG"
}

@test "a just-started container gets another try while its network comes up" {
    export MOCK_PCT_LIST="101:stopped"
    export MOCK_PCT_FAIL_FIRST_TRY="101"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Finished container 101"* ]]
}

@test "a container that was already running gets one try" {
    export MOCK_PCT_LIST="100:running"
    export MOCK_PCT_FAIL_FIRST_TRY="100"

    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Failed to check for updates on 100 (apt)"* ]]
}

@test "templates are skipped, not started" {
    export MOCK_PCT_LIST="100:running 900:stopped"
    export MOCK_PCT_TEMPLATES="900"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Skipping container 900 (template)"* ]]
    [[ "$output" == *"1 succeeded, 0 failed, 1 skipped"* ]]
    never_called "^pct start 900"
}

@test "takes a snapshot before the update" {
    export MOCK_PCT_LIST="100:running"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    snap=$(grep -n "^pct snapshot 100 lxc-update-" "$MOCK_PCT_CALL_LOG" | cut -d: -f1)
    update=$(grep -n "force-confold upgrade" "$MOCK_PCT_CALL_LOG" | cut -d: -f1)
    [ "$snap" -lt "$update" ]
}

@test "removes only its own oldest snapshots" {
    export MOCK_PCT_LIST="100:running"
    export MOCK_PCT_SNAPSHOTS="my-snapshot lxc-update-20260101-030000 lxc-update-20260108-030000"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep "^pct delsnapshot" "$MOCK_PCT_CALL_LOG")" = "pct delsnapshot 100 lxc-update-20260101-030000" ]
}

@test "still updates when the storage can't do snapshots" {
    export MOCK_PCT_LIST="100:running"
    export MOCK_PCT_NO_SNAPSHOT="100"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"No snapshot of 100"* ]]
    [[ "$output" == *"Finished container 100"* ]]
}

@test "does not update when a snapshot should have worked but failed" {
    export MOCK_PCT_LIST="101:stopped"
    export MOCK_PCT_FAIL_SNAPSHOT="101"

    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"so it was not updated"* ]]
    never_called "force-confold"
    grep -q "^pct shutdown 101 " "$MOCK_PCT_CALL_LOG"
}

@test "--no-snapshot takes and removes no snapshots" {
    export MOCK_PCT_LIST="100:running"
    export MOCK_PCT_SNAPSHOTS="lxc-update-20260101-030000 lxc-update-20260108-030000 lxc-update-20260115-030000"

    run "$SCRIPT" --no-snapshot
    [ "$status" -eq 0 ]
    never_called "^pct (del)?snapshot"
}

@test "bad options are refused before anything runs" {
    for args in "-c" "-c abc" "--nonsense"; do
        # shellcheck disable=SC2086
        run "$SCRIPT" $args
        [ "$status" -eq 2 ]
    done
    [ ! -s "$MOCK_PCT_CALL_LOG" ]
}

@test "the log file has no color codes" {
    export MOCK_PCT_LIST="100:running"

    run "$SCRIPT"
    ! grep -q $'\033' "$LXC_UPDATE_LOGDIR"/*.log
}

@test "finds pct in /usr/sbin when cron doesn't search there" {
    export MOCK_PCT_LIST="100:running"

    PATH="$BATS_TEST_DIRNAME/mocks:/usr/bin:/bin" run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q ":/usr/sbin" "$MOCK_PCT_CALL_LOG.path"
}

@test "fails when pct is missing" {
    command -v pct | grep -q "^$BATS_TEST_DIRNAME/mocks/" || skip "needs the mock pct"
    [ ! -e /usr/sbin/pct ] || skip "this machine has a real pct"

    PATH="/usr/bin:/bin" run "$SCRIPT" --dry-run
    [ "$status" -eq 1 ]
    [[ "$output" == *"Can't find pct"* ]]
}

@test "fails when the container list can't be read" {
    export MOCK_PCT_LIST="100:running"
    export MOCK_PCT_FAIL_LIST=1

    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Could not get the list of containers"* ]]
    [[ "$output" != *"Results:"* ]]
}

@test "a host without containers is not an error" {
    export MOCK_PCT_LIST=""

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"0 succeeded, 0 failed, 0 skipped"* ]]
}

@test "--version works without Proxmox" {
    PATH="/usr/bin:/bin" run "$SCRIPT" --version
    [ "$status" -eq 0 ]
    [[ "$output" =~ ^lxc-update\ [0-9]+\.[0-9]+ ]]
}

@test "--schedule sets up a weekly timer and starts nothing" {
    run "$SCRIPT" --schedule
    [ "$status" -eq 0 ]
    [[ "$output" == *"Schedule: on (Sun 03:00)"* ]]
    [[ "$output" == *"Next run: "* ]]
    grep -q "^OnCalendar=Sun 03:00$" "$TIMER"
    grep -q "^ExecStart=$LXC_UPDATE_INSTALL_PATH$" "$SERVICE"
    grep -q "^systemctl enable .*lxc-update.timer" "$TEST_TMPDIR/calls"
    [ ! -s "$MOCK_PCT_CALL_LOG" ]
}

@test "a missed run waits until Proxmox has started its containers" {
    run "$SCRIPT" --schedule
    grep -q "^Persistent=true$" "$TIMER"
    grep -q "^After=.*pve-guests.service" "$SERVICE"
}

@test "--schedule takes daily or a systemd time, and replaces the old schedule" {
    run "$SCRIPT" --schedule daily
    [ "$status" -eq 0 ]
    grep -q "^OnCalendar=03:00$" "$TIMER"

    run "$SCRIPT" --schedule "Sat 22:00"
    [ "$status" -eq 0 ]
    [ "$(grep OnCalendar "$TIMER")" = "OnCalendar=Sat 22:00" ]
}

@test "changing the schedule doesn't count as a missed run" {
    mkdir -p "$LXC_UPDATE_STAMP_DIR"
    touch -d "2026-01-01" "$LXC_UPDATE_STAMP_DIR/stamp-lxc-update.timer"

    run "$SCRIPT" --schedule daily
    [ "$status" -eq 0 ]
    [ -n "$(find "$LXC_UPDATE_STAMP_DIR/stamp-lxc-update.timer" -mmin -1)" ]
}

@test "--schedule off removes the timer, also when there is none" {
    "$SCRIPT" --schedule
    run "$SCRIPT" --schedule off
    [ "$status" -eq 0 ]
    [ ! -e "$TIMER" ]
    [ ! -e "$SERVICE" ]

    run "$SCRIPT" --schedule off
    [ "$status" -eq 0 ]
    [[ "$output" == *"not scheduled"* ]]
}

@test "--schedule status says whether it is on" {
    run "$SCRIPT" --schedule status
    [ "$status" -eq 0 ]
    [[ "$output" == *"Schedule: off"* ]]

    "$SCRIPT" --schedule
    run "$SCRIPT" --schedule status
    [[ "$output" == *"Schedule: on"* ]]
    [[ "$output" == *"Last run: none"* ]]
}

@test "--schedule stops when cron already runs the script" {
    export MOCK_CRONTAB="0 3 * * 0 /usr/bin/lxc-update >/dev/null"

    run "$SCRIPT" --schedule
    [ "$status" -eq 1 ]
    [[ "$output" == *"Cron already runs lxc-update"* ]]
    [[ "$output" == *"$MOCK_CRONTAB"* ]]
    [ ! -e "$TIMER" ]
}

@test "--schedule ignores cron lines that are commented out" {
    export MOCK_CRONTAB="# 0 3 * * 0 /usr/bin/lxc-update"

    run "$SCRIPT" --schedule
    [ "$status" -eq 0 ]
}

@test "--schedule refuses bad times and other options" {
    for args in "sometimes" "--dry-run" "daily -c 100"; do
        # shellcheck disable=SC2086
        run "$SCRIPT" --schedule $args
        [ "$status" -eq 2 ]
    done
    run "$SCRIPT" --no-snapshot --schedule
    [ "$status" -eq 2 ]
    [ ! -e "$TIMER" ]
}

@test "--schedule needs the script to be installed" {
    rm "$LXC_UPDATE_INSTALL_PATH"

    run "$SCRIPT" --schedule
    [ "$status" -eq 1 ]
    [[ "$output" == *"Install the script"* ]]
    [ ! -e "$TIMER" ]
}

@test "--schedule fails when systemd refuses the timer" {
    export MOCK_SYSTEMCTL_FAIL="enable"

    run "$SCRIPT" --schedule
    [ "$status" -eq 1 ]
    [[ "$output" == *"Could not turn on"* ]]
}

@test "no snapshot and no upgrade when there is nothing to update" {
    export MOCK_PCT_LIST="100:running 200:running 201:running"
    export MOCK_PCT_PKGMGR="200:dnf 201:yum"
    export MOCK_PCT_UP_TO_DATE="100 200 201"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Container 100 is already up to date (apt)"* ]]
    [[ "$output" == *"Container 200 is already up to date (dnf)"* ]]
    [[ "$output" == *"Container 201 is already up to date (yum)"* ]]
    never_called "^pct snapshot"
    never_called "autoremove"
}

@test "no snapshot when looking for updates fails" {
    export MOCK_PCT_LIST="100:running"
    export MOCK_PCT_FAIL_UPDATE="100"

    run "$SCRIPT"
    [ "$status" -eq 1 ]
    never_called "^pct snapshot"
}

@test "a stopped container without updates is shut down again" {
    export MOCK_PCT_LIST="101:stopped"
    export MOCK_PCT_UP_TO_DATE="101"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q "^pct shutdown 101 " "$MOCK_PCT_CALL_LOG"
}

# Starts the script in the background and sends it a signal mid-upgrade
signal_during_upgrade() {
    "$SCRIPT" > "$TEST_TMPDIR/out" 2>&1 3>&- &
    local pid=$!
    for _ in $(seq 100); do
        grep -q "force-confold upgrade" "$MOCK_PCT_CALL_LOG" && break
        sleep 0.1
    done
    kill -"$1" "$pid"
    status=0
    wait "$pid" || status=$?
}

@test "closing the shell doesn't cut the run off" {
    export MOCK_PCT_LIST="101:stopped 102:stopped"
    export MOCK_PCT_SLOW_UPGRADE="101"

    signal_during_upgrade HUP
    [ "$status" -eq 0 ]
    grep -q "^pct shutdown 101 " "$MOCK_PCT_CALL_LOG"
    grep -q "^pct shutdown 102 " "$MOCK_PCT_CALL_LOG"
    grep -q "2 succeeded" "$LXC_UPDATE_LOGDIR"/*.log
}

@test "a stop request finishes the container at hand, then ends the run" {
    export MOCK_PCT_LIST="101:stopped 102:stopped"
    export MOCK_PCT_SLOW_UPGRADE="101"

    signal_during_upgrade TERM
    [ "$status" -eq 1 ]
    grep -q "Stopping after this container" "$TEST_TMPDIR/out"
    grep -q "^pct shutdown 101 " "$MOCK_PCT_CALL_LOG"
    never_called "^pct start 102"
    grep -q "Stopped early" "$TEST_TMPDIR/out"
}
