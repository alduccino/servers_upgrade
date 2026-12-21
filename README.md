# servers_upgrade

Unattended release upgrade for **Debian**, **Ubuntu** and **Fedora** servers.

One script detects the distribution, works out the newest release it should move to, and upgrades the machine, answering every prompt on its own, rebooting as needed and resuming after each reboot until it is done. You can start it and walk away.

| Distribution | Target |
|---|---|
| Ubuntu | Latest **LTS** (e.g. 22.04 → 24.04 → next LTS) |
| Debian | Current **stable** (one major release per hop) |
| Fedora | Latest **stable** (up to two releases per hop) |

> ⚠️ **A release upgrade can leave a server unbootable.** Take a snapshot or backup first (for example a Proxmox VM snapshot) and make sure you have console access in case SSH doesn't come back.

---

## Quick start

Older or minimal servers (for example Ubuntu 22.04) often don't have `git` installed, so the simplest way is to download the script directly. Use whichever of `wget` or `curl` your server has:

```bash
# With wget
wget -O servers-upgrade.sh https://raw.githubusercontent.com/alduccino/servers_upgrade/refs/heads/main/servers-upgrade.sh

# ...or with curl
curl -fsSL -o servers-upgrade.sh https://raw.githubusercontent.com/alduccino/servers_upgrade/refs/heads/main/servers-upgrade.sh
```

Then run it:

```bash
# 1. See what would happen (changes nothing)
sudo bash servers-upgrade.sh --dry-run

# 2. Run the upgrade
sudo bash servers-upgrade.sh --yes
```

> Download the file first and then run it. Piping it straight into `bash` (`curl ... | sudo bash`) is not supported, because the script copies itself to `/usr/local/sbin/` so it can resume after reboots.

If you prefer git, `git clone https://github.com/alduccino/servers_upgrade.git` works too.

The upgrade runs in the background as a systemd unit, so you can safely disconnect from SSH. Follow progress with:

```bash
tail -f /var/log/auto-release-upgrade.log
```

The server will reboot by itself, possibly several times. When the log shows `UPGRADE FINISHED`, the machine is on the latest release.

---

## Requirements

- Debian, Ubuntu or Fedora with **systemd**
- Root privileges (`sudo`)
- `curl` installed (`sudo apt install curl` on Debian/Ubuntu, `sudo dnf install curl` on Fedora)
- Working internet access to the distribution mirrors
- About **5 GB free** on `/` and 200 MB free on `/boot` (if it is a separate mount)
- Console access (physical, IPMI, or hypervisor) as a safety net

---

## Options

| Option | Description |
|---|---|
| `-y`, `--yes` | Skip the confirmation prompt. Required when not running on a terminal. |
| `-n`, `--dry-run` | Show the detected system and the planned upgrade, change nothing. |
| `--no-reboot` | Do the upgrade work but don't reboot. You must reboot yourself, and multi-hop upgrades will **not** continue automatically. |
| `--max-hops N` | Maximum number of release hops in one run (default: `5`). |
| `--foreground` | Run in the foreground instead of detaching with `systemd-run`. |
| `--cleanup` | Remove leftover resume unit, state file and temporary configs after an aborted run. |
| `-h`, `--help` | Show help. |

Examples:

```bash
# Upgrade only one release step, then stop
sudo bash servers-upgrade.sh --yes --max-hops 1

# Watch it live in your terminal instead of detaching
sudo bash servers-upgrade.sh --yes --foreground
```

---

## How it works

1. **Detects the OS** from `/etc/os-release` and finds the newest suitable release:
   - Ubuntu: Canonical's LTS metadata, confirmed with `do-release-upgrade -c`
   - Debian: the `stable` Release file on `deb.debian.org`
   - Fedora: the newest release directory on `dl.fedoraproject.org` that has repository metadata
2. **Detaches** from your session using `systemd-run`, so a dropped SSH connection cannot interrupt it.
3. **Answers all questions automatically:**
   - existing config files are kept (`--force-confdef --force-confold`)
   - services are restarted without asking (needrestart set to automatic)
   - debconf dialogs, pagers and apt-listchanges prompts are disabled
   - Ubuntu runs `do-release-upgrade -f DistUpgradeViewNonInteractive`
   - Fedora runs `dnf system-upgrade download -y --allowerasing`
4. **Reboots and resumes.** Before each reboot a temporary systemd unit (`auto-release-upgrade-resume.service`) is installed. After boot it continues with the next hop, and removes itself when the target is reached.
5. **Fails safe.** If the OS version is unchanged after a reboot, or any step fails, the resume unit is removed so the server cannot get stuck in a reboot loop. The reason is written to the log.

### Per-distribution details

**Ubuntu** – Sets `Prompt=lts` in `/etc/update-manager/release-upgrades`, brings the current release fully up to date, then runs the release upgrader. A new LTS usually only becomes available after its `.1` point release; until then the script reports that nothing is available.

**Debian** – Brings the current release up to date, then rewrites the APT sources for the next release and runs `upgrade --without-new-pkgs`, `full-upgrade` and `autoremove --purge`. Debian only supports upgrading one major release at a time, so older systems are stepped up through each release (e.g. 11 → 12 → 13). Components `contrib`, `non-free` and `non-free-firmware` are preserved.

**Fedora** – Updates the system, installs the system-upgrade plugin, downloads the next release and triggers the offline upgrade reboot. It uses `dnf offline` on Fedora 41+ and `dnf system-upgrade` on older versions. If the download fails because of unavailable third-party repositories, it retries while skipping them.

---

## What to know before you run it

- **Third-party repositories are disabled.** On Debian they are moved to `/var/backups/auto-release-upgrade/apt-sources-<timestamp>/` and a fresh `sources.list` pointing at `deb.debian.org` is written (custom mirrors are replaced). Ubuntu's upgrader disables third-party repos itself. Re-enable the ones that support the new release afterwards.
- **Not supported (the script refuses to run):**
  - Raspberry Pi OS
  - Debian testing/unstable and Fedora Rawhide
  - Image-based Fedora variants (Silverblue, CoreOS, anything using ostree)
  - Fedora inside a container
  - Derivatives such as Linux Mint or Pop!_OS
- **Debian/Ubuntu in LXC containers** are allowed, with a warning.
- **Held packages** (`apt-mark showhold`) can block an upgrade; the script warns about them.
- **Your configuration files are kept as they are.** New package defaults are not applied, so review `.dpkg-dist` / `.rpmnew` files later if you want the new defaults.
- **Services can be briefly interrupted** while they are restarted, and the server is unavailable during each reboot.

---

## Known blockers

The script checks for these before it changes anything and stops with instructions.

**RabbitMQ on Ubuntu 22.04 (also affects OnlyOffice Document Server)** – Ubuntu's upgrader refuses to go from 22.04 to 24.04 while `rabbitmq-server` is installed ([LP #2074309](https://bugs.launchpad.net/bugs/2074309)): RabbitMQ 3.9 cannot be upgraded in place to 3.12, and forcing it leaves RabbitMQ unable to start. Remove it before the upgrade and reinstall it afterwards:

```bash
apt-get purge -s rabbitmq-server | grep '^Remv'   # what else would be removed? (simulation)
apt-get purge -y rabbitmq-server                  # stop dependent services first
sudo bash servers-upgrade.sh --yes
# after the upgrade:
apt-get install -y rabbitmq-server
```

If an application package such as `onlyoffice-documentserver` would be removed as well, back up its config and data first and reinstall it after the upgrade.

---

## Files and paths

| Path | Purpose |
|---|---|
| `/var/log/auto-release-upgrade.log` | Full log of every run |
| `/usr/local/sbin/auto-release-upgrade` | Copy of the script used for detached runs and resuming |
| `/var/lib/auto-release-upgrade/state` | Progress state between reboots (removed when finished) |
| `/etc/systemd/system/auto-release-upgrade-resume.service` | Temporary resume unit (removed when finished) |
| `/var/backups/auto-release-upgrade/` | Debian: backup of the original APT sources |
| `/var/log/dist-upgrade/` | Ubuntu upgrader's own logs |

---

## Troubleshooting

**Check whether it's still running**

```bash
systemctl status auto-release-upgrade-run
journalctl -u auto-release-upgrade-run -u auto-release-upgrade-resume
tail -n 50 /var/log/auto-release-upgrade.log
```

**"Leftover state from an earlier run found"** – A previous run was interrupted. Read the log to see why, then clear the leftovers:

```bash
sudo bash servers-upgrade.sh --cleanup
```

**"Still on version X after the reboot"** – The last upgrade step did not complete. Check the log, plus `/var/log/dist-upgrade/` on Ubuntu or `dnf history` on Fedora. The script stops and does not retry on its own.

**Nothing to do, but you expected an upgrade** – On Ubuntu, the new LTS may not be offered yet (usually until the `.1` release). On Fedora, the next release must be published on the mirrors.

**The upgrader fails right away** – The script copies the upgrader's own error (from `/var/log/dist-upgrade/main.log`) into its log. Read the last lines of `/var/log/auto-release-upgrade.log`; see also [Known blockers](#known-blockers).

**Server doesn't come back after a reboot** – Use the console. Roll back to your snapshot if the upgrade left the system unbootable.

---

## After the upgrade

```bash
cat /etc/os-release          # confirm the new version
systemctl --failed           # look for failed services
sudo reboot                  # if the log says a reboot is recommended (new kernel)
```

Then re-enable any third-party repositories that support the new release, and check your important services.

---

## Disclaimer

This script performs major system changes. It is provided as is, without warranty. Test it on a non-critical machine or VM before using it on a server you care about, and always have a backup.
