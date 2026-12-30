# LXC Container Update Script

A bash script for automating package updates across all LXC containers on a Proxmox VE host.

## Features

- Automatically updates all LXC containers, auto-detecting `apt`, `dnf`, or `yum` per container at runtime
- Takes a snapshot before each update, where the storage supports it
- Handles stopped containers (starts them, updates, then shuts them down cleanly)
- Skips templates
- Prevents concurrent runs with `flock`-based locking
- Pre-flight internet connectivity check
- External exclude list configuration file
- Automatic log rotation (30-day retention)
- Results summary with success/failure/skipped counts
- Color-coded output

## Requirements

- Proxmox VE host
- Root access
- LXC containers with `apt`, `dnf`, or `yum` available (Debian/Ubuntu, Fedora/RHEL/Rocky/Alma, and older CentOS/RHEL7-era containers are all supported). The package manager is auto-detected per container — no configuration needed, and a mix of distributions across containers is fine.

## Installation

### Quick Install

Clone the repo to your Proxmox host and run the installer:

```bash
git clone https://github.com/Slade-Bennett/Proxmox-LXC-Updater.git && cd Proxmox-LXC-Updater
chmod +x install.sh
sudo ./install.sh
```

The installer will:
- Copy the script to `/usr/bin/lxc-update`
- Create `/etc/lxc-update/` config directory
- Create an empty exclude list file
- Create the log directory

### Manual Install

1. Copy the script to your Proxmox host:
   ```bash
   scp update.sh root@proxmox:/usr/bin/lxc-update
   chmod +x /usr/bin/lxc-update
   ```

2. Create the config directory:
   ```bash
   mkdir -p /etc/lxc-update
   cp exclude.list.example /etc/lxc-update/exclude.list
   ```

## Usage

Run manually:
```bash
lxc-update
```

### Options

| Flag | Description |
|------|-------------|
| `-c, --container <CTID>` | Update only this container. Repeatable or comma-separated (`-c 100,105`). Bypasses the exclude list, since an explicit target is an explicit request. |
| `-n, --dry-run` | Show what would happen without starting/stopping containers or updating packages. |
| `--no-snapshot` | Don't take a snapshot before updating. |
| `-V, --version` | Show the installed version. |
| `-h, --help` | Show the help message. |

```bash
lxc-update --dry-run          # preview a full run
lxc-update -c 105              # update just container 105, even if it's on the exclude list
```

### Undoing an Update

Before updating a container, the script takes a snapshot named `lxc-update-<date>-<time>` and keeps the two newest per container. It never touches snapshots you made yourself.

```bash
pct listsnapshot 105                              # find the snapshot
pct rollback 105 lxc-update-20260128-030000       # go back to it
```

A rollback returns the **whole container** to that moment, so any data written since is lost. On ZFS you can only roll back to the newest snapshot.

Containers on storage without snapshot support, or with a bind mount, are updated without one and the output says so. If a snapshot should have worked but failed, for example because the storage is full, the container isn't updated and counts as failed. Snapshots grow as the container changes, so watch free space on thin-provisioned storage.

### Scheduled Updates (Cron)

Add to root's crontab for automatic weekly updates:
```bash
crontab -e
```

```cron
# Run every Sunday at 3:00 AM
0 3 * * 0 /usr/bin/lxc-update >> /var/log/lxc-update/cron.log 2>&1
```

## Configuration

### Excluding Containers

Edit `/etc/lxc-update/exclude.list` and add one CTID per line:

```
# Lines starting with # are ignored
100
105
110
```

Or use the command line:
```bash
echo "100" >> /etc/lxc-update/exclude.list
```

### Configuration Variables

Every path is overridable via environment variable, mainly useful for testing without touching real system paths:

| Variable | Env Var Override | Default | Description |
|----------|-------------------|---------|-------------|
| `LOGDIR` | `LXC_UPDATE_LOGDIR` | `/var/log/lxc-update` | Log file directory |
| `LOCKFILE` | `LXC_UPDATE_LOCKFILE` | `/tmp/lxc-update.lock` | Lock file path |
| `EXCLUDE_FILE` | `LXC_UPDATE_EXCLUDE_FILE` | `/etc/lxc-update/exclude.list` | Exclude list file |
| `LOG_RETENTION_DAYS` | `LXC_UPDATE_LOG_RETENTION_DAYS` | `30` | Days to keep log files |
| `CONTAINER_TIMEOUT` | `LXC_UPDATE_CONTAINER_TIMEOUT` | `600` | Seconds allowed per package manager step before a container is treated as hung |
| `SHUTDOWN_TIMEOUT` | `LXC_UPDATE_SHUTDOWN_TIMEOUT` | `60` | Seconds to wait for a clean shutdown before forcing it |
| `RETRY_DELAY` | `LXC_UPDATE_RETRY_DELAY` | `10` | Seconds between tries when a just-started container has no network yet |
| `SNAPSHOT_KEEP` | `LXC_UPDATE_SNAPSHOT_KEEP` | `2` | Snapshots to keep per container (`0` = don't take any) |

## How It Works

1. Acquires exclusive lock using `flock` to prevent concurrent runs
2. Cleans up log files older than 30 days
3. Loads exclude list from `/etc/lxc-update/exclude.list`
4. Checks that `pct` is available, then verifies internet connectivity via ping to `8.8.8.8`
5. Retrieves list of all containers using `pct list`
6. For each container:
   - Skips if in exclude list or a template
   - Starts container if stopped (remembers original state)
   - Waits for container to be ready (up to 10 seconds)
   - Detects the package manager present (checks for `dnf`, then `yum`, then `apt-get`, via `sh -c 'command -v …'` inside the container — not inferred from an OS name, so it stays correct even if a container's OS changes)
   - Takes a snapshot and removes its own older ones
   - Updates packages using whichever manager was detected, each step bounded by a timeout so one hung container can't block the rest of the run:
     - **apt**: `apt-get update`, `upgrade -y`, `autoremove -y`, noninteractively (`DEBIAN_FRONTEND=noninteractive`, existing conffiles kept on conflict). A repository that can't be reached counts as a failure
     - **dnf**: `dnf upgrade --refresh -y` (refreshes metadata and upgrades in one step), `dnf autoremove -y`
     - **yum**: `yum update -y`, `yum autoremove -y`
   - If no supported package manager is found, the container is counted as failed
   - Restores original stopped state if applicable, including when the container fails to start or has no supported package manager
7. Displays summary with success/failure/skipped counts

## Output Example

```
Starting LXC updates: Wed Jan 28 10:00:00 UTC 2026

Updating container 100...
Finished container 100

Updating container 101...
Finished container 101

Skipping container 105 (excluded)

Update complete: Wed Jan 28 10:05:00 UTC 2026
Results: 2 succeeded, 0 failed, 1 skipped
```

## Limitations

- Supports containers using `apt`, `dnf`, or `yum`; containers using other package managers (e.g. `apk`, `zypper`, `pacman`) are skipped and counted as failed
- Requires containers to have network access
- No parallel execution (updates containers sequentially)

## Continuous Integration (Jenkins)

This repo includes a `Jenkinsfile` that lints the script and runs a test suite against a mocked `pct` command — no real Proxmox host or containers involved, so it's safe to run on any Jenkins worker with `shellcheck` and [Bats](https://github.com/bats-core/bats-core) installed.

Pipeline stages: **Lint** (`bash -n` + `shellcheck` on both scripts) → **Test** (`bats tests/`, exercising exclude-list handling, snapshots, templates, stopped/running state restoration, apt/dnf/yum detection and failure paths, and unsupported-package-manager handling, all against `tests/mocks/pct`, a fake `pct` command scripted via environment variables).

Real end-to-end testing against actual LXC containers would require a Jenkins agent with `pct` access on the Proxmox host itself, which is a much bigger privilege grant than this pipeline needs — the mocked test suite is the intended way to validate logic changes.

## Repository Files

| File | Description |
|------|-------------|
| `update.sh` | Main update script |
| `install.sh` | Installer script |
| `exclude.list.example` | Example exclude list template |
| `LICENSE` | MIT License |

## Installed Files

| Path | Description |
|------|-------------|
| `/usr/bin/lxc-update` | Installed script |
| `/etc/lxc-update/exclude.list` | Container exclusion list |
| `/var/log/lxc-update/` | Log directory |
| `/var/log/lxc-update/YYYY-MM-DD.log` | Daily log files |
| `/tmp/lxc-update.lock` | Lock file (auto-released) |

## 📜 License

This project is licensed under the **[MIT License](LICENSE)** - feel free to use, modify, and distribute.

---