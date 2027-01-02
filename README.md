<p align="center">
  <img src="assets/banner.png" alt="LXC Updater: updates every container on a Proxmox host" width="100%">
</p>

<p align="center">
  <a href="update.sh"><img src="https://img.shields.io/badge/dynamic/regex?url=https%3A%2F%2Fraw.githubusercontent.com%2FSlade-Bennett%2Fpve-lxc-update%2Fmain%2Fupdate.sh&search=%5EVERSION%3D%22(%5B0-9.%5D%2B)%22&replace=%241&flags=m&label=version&labelColor=2b3034&color=c4342d" alt="Current version"></a>
  <img src="https://img.shields.io/badge/Proxmox%20VE-LXC-c4342d?labelColor=2b3034&logo=proxmox&logoColor=white" alt="For Proxmox VE containers">
  <img src="https://img.shields.io/badge/works%20with-apt%20%7C%20dnf%20%7C%20yum-c4342d?labelColor=2b3034" alt="Works with apt, dnf and yum">
  <a href="https://github.com/Slade-Bennett/pve-lxc-update/actions/workflows/tests.yml"><img src="https://img.shields.io/github/actions/workflow/status/Slade-Bennett/pve-lxc-update/tests.yml?branch=main&label=tests&labelColor=2b3034" alt="Tests status"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/Slade-Bennett/pve-lxc-update?labelColor=2b3034&color=c4342d" alt="License"></a>
</p>

LXC Updater updates the packages in all your Proxmox containers with one command. It works out which package manager each container uses, takes a snapshot before changing anything so you can undo a bad update, and puts containers that were stopped back the way they were.

## Install

Run this as root on the Proxmox host:

```bash
curl -fsSL https://raw.githubusercontent.com/Slade-Bennett/pve-lxc-update/main/update.sh -o /usr/bin/lxc-update && chmod +x /usr/bin/lxc-update
```

Then see what it would do, without changing anything:

```bash
lxc-update --dry-run
```

To update to a newer version, run the install command again while no update is running. Your settings are kept.

<p align="center">
  <img src="assets/demo.gif" alt="lxc-update updating three containers and skipping two, then listing the snapshot it took" width="820">
  <br>
  <sub>Recorded with simulated containers, with the waiting shortened.</sub>
</p>

## What it does

Containers are updated one at a time. For each one:

| Step | What happens |
|---|---|
| **Check** | Skips templates and anything on your [exclude list](#skipping-containers) |
| **Start** | Starts the container if it was stopped |
| **Detect** | Looks for `dnf`, `yum` or `apt-get` inside the container |
| **Look for updates** | Refreshes the package lists. If there is nothing to update, it goes straight to the last step |
| **Snapshot** | Takes a snapshot where the storage supports it, and keeps the two newest |
| **Update** | Upgrades all packages, then removes ones no longer needed |
| **Restore** | Shuts the container down again if it was stopped before |

Containers that were already running stay running. One that fails or hangs is counted as failed, and the rest still get updated.

Closing the shell doesn't stop a run. To follow it again, open the log:

```bash
tail -f /var/log/lxc-update/$(date +%F).log
```

Ctrl+C finishes the container it is working on, shuts it down if it was stopped before, and then ends the run.

> [!NOTE]
> Containers need internet access. Those using another package manager, such as `apk` on Alpine, are counted as failed. Add them to the exclude list.

## Usage

```bash
lxc-update                    # update every container
lxc-update --dry-run          # show what would happen
lxc-update -c 105             # update one container
lxc-update -c 100,105         # update several
```

| Option | What it does |
|---|---|
| `-c`, `--container <ID>` | Updates only these containers, even if they are on the exclude list |
| `-n`, `--dry-run` | Shows what would happen without changing anything |
| `--no-snapshot` | Doesn't take snapshots |
| `--schedule [WHEN]` | Runs it [automatically](#running-it-on-a-schedule) |
| `-V`, `--version` | Shows the installed version |
| `-h`, `--help` | Shows the help |

## Undoing an update

Find the snapshot, then go back to it:

```bash
pct listsnapshot 105
pct rollback 105 lxc-update-20260128-030000
```

> [!WARNING]
> A rollback returns the **whole container** to that moment. Any data written since is lost.

Snapshots are named `lxc-update-<date>-<time>`. Only the script's own older ones are removed, never yours.

<details>
<summary><b>When there is no snapshot, and other limits</b></summary>

- Containers on storage without snapshot support, or with a bind mount, are updated without one. The output says so.
- If a snapshot should have worked but failed, for example because the storage is full, the container is not updated and counts as failed.
- On ZFS you can only roll back to the newest snapshot.
- Snapshots grow as the container changes, so watch the free space on thin-provisioned storage.

</details>

## Skipping containers

Put one container ID per line in `/etc/lxc-update/exclude.list`:

```bash
mkdir -p /etc/lxc-update
echo 105 >> /etc/lxc-update/exclude.list
```

Lines starting with `#` are ignored.

## Running it on a schedule

Once it has worked by hand, let it run every Sunday at 3:00 AM:

```bash
lxc-update --schedule
```

| Command | What it does |
|---|---|
| `lxc-update --schedule daily` | Runs every day at 3:00 AM |
| `lxc-update --schedule "Sat 22:00"` | Runs at a time you choose |
| `lxc-update --schedule status` | Shows the schedule, the next run and how the last one went |
| `lxc-update --schedule off` | Turns it off |

This sets up a systemd timer. If the host was off at the scheduled time, the update runs after the next boot, once Proxmox has started its containers.

Each run is written to `/var/log/lxc-update/`, in one file per day that is kept for 30 days. Only one run can be active at a time.

<details>
<summary><b>More about times, and using cron instead</b></summary>

Times use systemd's format. To check one before using it:

```bash
systemd-analyze calendar "*-*-01 04:00"    # the 1st of every month at 4:00 AM
```

If you prefer cron, add this line with `crontab -e`. Use one or the other: `--schedule` won't turn on while cron runs `lxc-update`, so containers aren't updated twice.

```cron
0 3 * * 0 /usr/bin/lxc-update >/dev/null
```

</details>

## Settings

<details>
<summary><b>Environment variables</b></summary>

| Variable | Default | What it sets |
|---|---|---|
| `LXC_UPDATE_SNAPSHOT_KEEP` | `2` | Snapshots to keep per container. `0` turns snapshots off |
| `LXC_UPDATE_CONTAINER_TIMEOUT` | `600` | Seconds allowed for each package manager step |
| `LXC_UPDATE_SHUTDOWN_TIMEOUT` | `60` | Seconds allowed for a clean shutdown before it is forced |
| `LXC_UPDATE_RETRY_DELAY` | `10` | Seconds between tries when a container that was just started has no network yet |
| `LXC_UPDATE_LOG_RETENTION_DAYS` | `30` | Days to keep log files |
| `LXC_UPDATE_LOGDIR` | `/var/log/lxc-update` | Where logs go |
| `LXC_UPDATE_EXCLUDE_FILE` | `/etc/lxc-update/exclude.list` | The exclude list |
| `LXC_UPDATE_LOCKFILE` | `/tmp/lxc-update.lock` | Prevents two runs at once |

Set one for a single run by putting it in front of the command:

```bash
LXC_UPDATE_SNAPSHOT_KEEP=5 lxc-update
```

For scheduled runs, open the service's settings with `systemctl edit lxc-update.service` and add:

```ini
[Service]
Environment=LXC_UPDATE_SNAPSHOT_KEEP=5
```

</details>

<details>
<summary><b>Exit codes</b></summary>

| Code | Meaning |
|---|---|
| `0` | Everything was updated or skipped |
| `1` | At least one container failed, or it could not start |
| `2` | An option or its value was not recognized |

</details>

## Troubleshooting

Start with the newest file in `/var/log/lxc-update/`. It holds the full output of the package managers, which the screen leaves out.

<details>
<summary><b>&quot;Failed to check for updates&quot;</b></summary>

The container couldn't download its package lists. Check its network first, then its repositories. A single repository that can't be reached is enough to fail an apt container.

```bash
pct exec 105 -- apt-get update
```

</details>

<details>
<summary><b>&quot;No internet connection&quot;</b></summary>

The host pings `8.8.8.8` before it starts. If your firewall blocks ping, the script stops here even when the internet works.

</details>

<details>
<summary><b>&quot;Could not take a snapshot&quot;</b></summary>

The log has the reason, usually full storage or a container locked by a backup. Fix that and run it again, or update without a snapshot:

```bash
lxc-update --no-snapshot -c 105
```

</details>

<details>
<summary><b>&quot;Could not detect a supported package manager&quot;</b></summary>

The container doesn't have `apt-get`, `dnf` or `yum`. Add it to the exclude list.

</details>

## Uninstall

```bash
lxc-update --schedule off
rm /usr/bin/lxc-update
rm -r /etc/lxc-update /var/log/lxc-update
```

If you used cron instead, remove the line with `crontab -e`. Snapshots stay until you delete them with `pct delsnapshot`.

## Development

The tests run against stand-ins for `pct` and `systemctl`, so they need no Proxmox host and touch no real containers or timers. You need [Bats](https://github.com/bats-core/bats-core) and `shellcheck`.

```bash
shellcheck update.sh
bats tests/
```

GitHub Actions runs the same checks on every push, and the `Jenkinsfile` runs them in my home lab.

---

Setting up a new Proxmox node? See [PVE Primer](https://github.com/Slade-Bennett/pve-primer).
