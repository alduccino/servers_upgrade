#!/usr/bin/env bash
# =============================================================================
# auto-release-upgrade — unattended release upgrade for Debian, Ubuntu, Fedora
#
#   Ubuntu : upgrades to the latest LTS (22.04 -> 24.04 -> 26.04 ...)
#   Debian : upgrades to the current "stable" (one major release per hop)
#   Fedora : upgrades to the latest stable release (up to 2 releases per hop)
#
# How it works
#   * Detects the distro and the newest release it should move to.
#   * Runs detached from your SSH session (systemd-run), so a dropped
#     connection cannot kill it halfway.
#   * Answers every prompt non-interactively (keeps your existing config files,
#     restarts services without asking, no pagers, no debconf dialogs).
#   * Reboots when needed and resumes by itself after the reboot through a
#     temporary systemd unit, repeating until the target release is reached.
#   * Logs everything to /var/log/auto-release-upgrade.log
#
# !! A release upgrade can fail and leave a server unbootable. Take a snapshot
# !! or backup (Proxmox snapshot, etc.) BEFORE running this, and make sure you
# !! have console access in case SSH does not come back.
#
# Usage:  sudo ./auto-release-upgrade.sh --yes
#         sudo ./auto-release-upgrade.sh --dry-run
# =============================================================================
set -Eeuo pipefail
shopt -s nullglob

readonly PROG="auto-release-upgrade"
readonly INSTALL_PATH="/usr/local/sbin/${PROG}"
readonly STATE_DIR="/var/lib/${PROG}"
readonly STATE_FILE="${STATE_DIR}/state"
readonly LOG_FILE="/var/log/${PROG}.log"
readonly RESUME_UNIT="${PROG}-resume.service"
readonly RESUME_UNIT_PATH="/etc/systemd/system/${RESUME_UNIT}"
readonly RUN_UNIT="${PROG}-run"
readonly BACKUP_ROOT="/var/backups/${PROG}"
readonly APT_CONF="/etc/apt/apt.conf.d/99-${PROG}"
readonly APT_CONF_ARCHIVE="/etc/apt/apt.conf.d/99-${PROG}-archive"
readonly NEEDRESTART_CONF="/etc/needrestart/conf.d/99-${PROG}.conf"
readonly LOCK_FILE="/run/${PROG}.lock"
readonly DEBIAN_MIRROR="https://deb.debian.org/debian"
readonly FEDORA_RELEASES="https://dl.fedoraproject.org/pub/fedora/linux/releases"
readonly MIN_FREE_MB=5000
readonly FEDORA_MAX_JUMP=2

declare -A DEBIAN_CODENAMES=(
  [10]=buster [11]=bullseye [12]=bookworm [13]=trixie [14]=forky [15]=duke
)

DRY_RUN=0
ASSUME_YES=0
NO_REBOOT=0
FOREGROUND=0
RESUME=0
CLEANUP=0
MAX_HOPS=5

WORKER_ACTIVE=0
HOPS=0
FROM_VERSION=""
OS_ID=""
OS_VERSION_ID=""
OS_CODENAME=""
OS_PRETTY=""
NEXT_DESC=""
NEXT_VERSION=""
NEXT_CODENAME=""

# --------------------------------------------------------------------------- #
# Helpers
# --------------------------------------------------------------------------- #
log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { log "WARNING: $*"; }
die()  { log "ERROR: $*" >&2; fail_cleanup; exit 1; }

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Upgrades this server to the latest release (Ubuntu: latest LTS, Debian: stable,
Fedora: latest stable), fully unattended, rebooting as often as required.

Options:
  -y, --yes          Do not ask for confirmation (required for non-interactive use)
  -n, --dry-run      Only show what would be done
      --no-reboot    Do the work but do not reboot (you must reboot yourself;
                     multi-hop upgrades will NOT continue automatically)
      --max-hops N   Maximum number of release hops in one run (default: 5)
      --foreground   Run in the foreground instead of detaching with systemd-run
      --cleanup      Remove leftover resume unit / state / temporary configs
  -h, --help         Show this help

Log file: ${LOG_FILE}
EOF
}

ver_lt() { # true if $1 < $2 (version sort)
  [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" == "$1" ]]
}

fail_cleanup() {
  if (( WORKER_ACTIVE )); then
    log "Removing the resume hook so the server cannot loop on reboot."
    cleanup_runtime || true
  fi
}

cleanup_runtime() {
  systemctl disable "$RESUME_UNIT" >/dev/null 2>&1 || true
  rm -f "$RESUME_UNIT_PATH" "$STATE_FILE" "$APT_CONF" "$APT_CONF_ARCHIVE" "$NEEDRESTART_CONF"
  systemctl daemon-reload >/dev/null 2>&1 || true
}

on_err() {
  local rc=$1 line=$2 cmd=$3
  log "ERROR: command failed (exit ${rc}) at line ${line}: ${cmd}" >&2
  fail_cleanup
  exit "$rc"
}

# --------------------------------------------------------------------------- #
# OS detection and sanity checks
# --------------------------------------------------------------------------- #
detect_os() {
  [[ -r /etc/os-release ]] || die "/etc/os-release not found."
  eval "$(. /etc/os-release
    printf 'OS_ID=%q OS_VERSION_ID=%q OS_CODENAME=%q OS_PRETTY=%q' \
      "${ID:-}" "${VERSION_ID:-}" "${VERSION_CODENAME:-}" "${PRETTY_NAME:-}")"
}

check_supported() {
  case "$OS_ID" in
    debian|ubuntu|fedora) ;;
    *) die "Unsupported OS '${OS_ID}'. Only Debian, Ubuntu and Fedora are supported." ;;
  esac
  [[ -n "$OS_VERSION_ID" ]] || die "No VERSION_ID in /etc/os-release (testing/unstable/rawhide?). Not a stable release; refusing."
  [[ -d /run/systemd/system ]] || die "systemd is required (used for detaching and resuming after reboots)."
  command -v curl >/dev/null 2>&1 || die "curl is required. Install it first."
  if [[ -e /etc/rpi-issue || -e /etc/apt/sources.list.d/raspi.list ]]; then
    die "Raspberry Pi OS detected: its custom repositories make this script unsafe. Use the Raspberry Pi upgrade procedure instead."
  fi
  if [[ -e /run/ostree-booted ]]; then
    die "Image-based/atomic system (ostree) detected; use 'rpm-ostree rebase' instead."
  fi
}

# Problems that are known to make the distribution's own upgrader abort (or
# leave the system broken). Fail early with instructions instead of half-way.
check_known_blockers() {
  if [[ "$OS_ID" == ubuntu && "$OS_VERSION_ID" == "22.04" ]]; then
    if dpkg-query -W -f='${Status}' rabbitmq-server 2>/dev/null | grep -q 'install ok installed'; then
      log "BLOCKER: rabbitmq-server is installed."
      log "Ubuntu refuses to upgrade 22.04 -> 24.04 with it (LP: #2074309): RabbitMQ 3.9 -> 3.12"
      log "cannot be upgraded in place and the server would no longer start."
      log "What to do (take a snapshot/backup first):"
      log "  1. See what removing it would also remove:  apt-get purge -s rabbitmq-server | grep '^Remv'"
      log "  2. Stop the services that use it, then:     apt-get purge -y rabbitmq-server"
      log "  3. Run this script again."
      log "  4. After the upgrade, reinstall it:         apt-get install -y rabbitmq-server"
      log "If an application package (e.g. onlyoffice-documentserver) would be removed too,"
      log "back up its config/data first and reinstall it after the upgrade."
      die "Known blocker found; nothing was changed."
    fi
  fi
}

preflight() {
  local free_mb boot_mb holds
  free_mb=$(df -Pm / | awk 'NR==2{print $4}')
  if (( free_mb < MIN_FREE_MB )); then
    die "Only ${free_mb} MB free on /; at least ${MIN_FREE_MB} MB are required."
  fi
  if mountpoint -q /boot 2>/dev/null; then
    boot_mb=$(df -Pm /boot | awk 'NR==2{print $4}')
    if (( boot_mb < 200 )); then
      die "Only ${boot_mb} MB free on /boot; at least 200 MB are required (remove old kernels)."
    fi
  fi
  if command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --container -q; then
    if [[ "$OS_ID" == fedora ]]; then
      die "Fedora offline upgrades do not work inside containers."
    fi
    warn "Running inside a container; continuing."
  fi
  if [[ "$OS_ID" != fedora ]]; then
    holds=$(apt-mark showhold 2>/dev/null || true)
    if [[ -n "$holds" ]]; then
      warn "Held packages (may block the upgrade): ${holds//$'\n'/ }"
    fi
  fi
}

quiesce() {
  local units u
  case "$OS_ID" in
    fedora) units="dnf-makecache.timer dnf5-makecache.timer packagekit.service" ;;
    *)      units="apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service unattended-upgrades.service" ;;
  esac
  for u in $units; do systemctl stop "$u" >/dev/null 2>&1 || true; done
}

unquiesce() {
  case "$OS_ID" in
    fedora) systemctl start dnf-makecache.timer dnf5-makecache.timer >/dev/null 2>&1 || true ;;
    *)      systemctl start apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true ;;
  esac
}

# --------------------------------------------------------------------------- #
# Non-interactive APT configuration (Debian / Ubuntu)
# --------------------------------------------------------------------------- #
install_temp_config() {
  case "$OS_ID" in debian|ubuntu) ;; *) return 0 ;; esac

  cat >"$APT_CONF" <<'EOF'
// Temporary file written by auto-release-upgrade; removed when finished.
Dpkg::Options { "--force-confdef"; "--force-confold"; };
APT::Get::Assume-Yes "true";
APT::Color "0";
Dpkg::Use-Pty "0";
EOF

  mkdir -p /etc/needrestart/conf.d
  cat >"$NEEDRESTART_CONF" <<'EOF'
# Temporary file written by auto-release-upgrade
$nrconf{restart} = 'a';
$nrconf{kernelhints} = 0;
EOF

  if command -v debconf-set-selections >/dev/null 2>&1; then
    echo 'libc6 libraries/restart-without-asking boolean true' | debconf-set-selections || true
  fi
}

apt_get() {
  DEBIAN_FRONTEND=noninteractive \
  APT_LISTCHANGES_FRONTEND=none \
  NEEDRESTART_MODE=a \
  NEEDRESTART_SUSPEND=1 \
  UCF_FORCE_CONFFOLD=1 \
  apt-get -y -q \
    -o Dpkg::Use-Pty=0 \
    -o DPkg::Lock::Timeout=900 \
    -o Dpkg::Options::=--force-confdef \
    -o Dpkg::Options::=--force-confold \
    "$@"
}

apt_refresh_current() {
  apt_get update --allow-releaseinfo-change
  dpkg --configure -a --force-confdef --force-confold
  apt_get --fix-broken install
  apt_get upgrade
  apt_get full-upgrade
  apt_get autoremove --purge
}

# --------------------------------------------------------------------------- #
# Debian
# --------------------------------------------------------------------------- #
debian_find_target() {
  local rel stable_major stable_code cur next
  rel=$(curl -fsSL --retry 3 -m 60 "${DEBIAN_MIRROR}/dists/stable/Release") \
    || die "Cannot download the Debian 'stable' Release file."
  stable_major=$(awk -F': ' '/^Version:/{split($2,a,"."); print a[1]; exit}' <<<"$rel")
  stable_code=$(awk -F': ' '/^Codename:/{print $2; exit}' <<<"$rel")
  [[ "$stable_major" =~ ^[0-9]+$ && -n "$stable_code" ]] || die "Could not parse the Debian stable release info."

  cur=${OS_VERSION_ID%%.*}
  [[ "$cur" =~ ^[0-9]+$ ]] || die "Cannot parse Debian version '${OS_VERSION_ID}'."
  log "Debian: installed ${cur} (${OS_CODENAME}); latest stable is ${stable_major} (${stable_code})."

  if (( cur >= stable_major )); then
    return 1
  fi

  next=$((cur + 1))
  if (( next == stable_major )); then
    NEXT_CODENAME="$stable_code"
  else
    NEXT_CODENAME="${DEBIAN_CODENAMES[$next]:-}"
    [[ -n "$NEXT_CODENAME" ]] || die "Don't know the codename of Debian ${next}."
  fi
  NEXT_VERSION="$next"
  NEXT_DESC="Debian ${next} (${NEXT_CODENAME})"
  if (( next < stable_major )); then
    NEXT_DESC+=" — intermediate hop, Debian only supports one major release at a time; target is ${stable_code}"
  fi
  curl -fsI -m 30 "${DEBIAN_MIRROR}/dists/${NEXT_CODENAME}/Release" >/dev/null \
    || die "Release ${NEXT_CODENAME} is not available on ${DEBIAN_MIRROR}."
  return 0
}

# debian_write_sources CODENAME MAJOR main|archive
debian_write_sources() {
  local code=$1 major=$2 kind=$3 conf comps="main" backup f base secbase

  conf=$(cat /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources 2>/dev/null \
         | grep -vE '^[[:space:]]*#' || true)
  if grep -qE '(^|[[:space:]])contrib([[:space:]]|$)' <<<"$conf"; then comps+=" contrib"; fi
  if grep -qE '(^|[[:space:]])non-free([[:space:]]|$)' <<<"$conf"; then comps+=" non-free"; fi
  if (( major >= 12 )) && grep -qE '(^|[[:space:]])non-free(-firmware)?([[:space:]]|$)' <<<"$conf"; then
    comps+=" non-free-firmware"
  fi

  backup="${BACKUP_ROOT}/apt-sources-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$backup"
  if [[ -e /etc/apt/sources.list ]]; then cp -a /etc/apt/sources.list "$backup/"; fi
  for f in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    log "Moving APT source aside (third-party repos are disabled during the upgrade): ${f}"
    mv "$f" "$backup/"
  done
  log "Original APT sources backed up in ${backup}"

  if [[ "$kind" == archive ]]; then
    base="https://archive.debian.org/debian"
    printf 'Acquire::Check-Valid-Until "false";\n' >"$APT_CONF_ARCHIVE"
    cat >/etc/apt/sources.list <<EOF
# Generated by ${PROG} (archived release)
deb ${base} ${code} ${comps}
EOF
  else
    base="$DEBIAN_MIRROR"
    secbase="https://security.debian.org/debian-security"
    cat >/etc/apt/sources.list <<EOF
# Generated by ${PROG}
deb ${base} ${code} ${comps}
deb ${base} ${code}-updates ${comps}
deb ${secbase} ${code}-security ${comps}
EOF
  fi
}

debian_step() {
  # If the current release has already been moved to archive.debian.org, use it for the pre-upgrade update.
  if ! curl -fsI -m 30 "${DEBIAN_MIRROR}/dists/${OS_CODENAME}/Release" >/dev/null 2>&1; then
    warn "${OS_CODENAME} is no longer on deb.debian.org; using archive.debian.org for the preparation step."
    debian_write_sources "$OS_CODENAME" "${OS_VERSION_ID%%.*}" archive
  fi

  log "Updating the current release to its latest point release..."
  apt_refresh_current

  log "Switching APT sources to ${NEXT_CODENAME}..."
  rm -f "$APT_CONF_ARCHIVE"
  debian_write_sources "$NEXT_CODENAME" "$NEXT_VERSION" main

  log "Minimal upgrade, then full upgrade to ${NEXT_CODENAME} (this takes a while)..."
  apt_get update --allow-releaseinfo-change
  apt_get upgrade --without-new-pkgs
  apt_get full-upgrade
  apt_get autoremove --purge
  apt_get clean
}

# --------------------------------------------------------------------------- #
# Ubuntu
# --------------------------------------------------------------------------- #
ubuntu_prepare() {
  log "Preparing Ubuntu release upgrader..."
  apt_get update
  apt_get install update-manager-core
  if [[ -f /etc/update-manager/release-upgrades ]]; then
    if grep -qE '^[[:space:]]*Prompt=' /etc/update-manager/release-upgrades; then
      sed -i -E 's/^[[:space:]]*Prompt=.*/Prompt=lts/' /etc/update-manager/release-upgrades
    else
      printf '\n[DEFAULT]\nPrompt=lts\n' >>/etc/update-manager/release-upgrades
    fi
  else
    mkdir -p /etc/update-manager
    printf '[DEFAULT]\nPrompt=lts\n' >/etc/update-manager/release-upgrades
  fi
}

ubuntu_find_target() {
  local mode=$1 latest out
  if [[ "$mode" == plan ]]; then
    latest=$(curl -fsSL --retry 3 -m 60 https://changelogs.ubuntu.com/meta-release-lts \
      | awk 'BEGIN{RS="";FS="\n"} {
          v="";s="";
          for(i=1;i<=NF;i++){
            if($i ~ /^Version:/){v=$i; sub(/^Version:[ \t]*/,"",v)}
            if($i ~ /^Supported:/){s=$i; sub(/^Supported:[ \t]*/,"",s)}
          }
          if(s=="1" && v!=""){split(v,a," "); split(a[1],b,"."); last=b[1]"."b[2]}
        } END{print last}') || true
    [[ -n "$latest" ]] || die "Cannot determine the latest Ubuntu LTS from Canonical's metadata."
    log "Ubuntu: installed ${OS_VERSION_ID}; latest LTS is ${latest}."
    if ! ver_lt "$OS_VERSION_ID" "$latest"; then return 1; fi
    NEXT_DESC="next Ubuntu release on the way to ${latest} LTS (may take several hops)"
    return 0
  fi

  out=$(do-release-upgrade -c 2>&1 || true)
  if grep -q 'New release' <<<"$out"; then
    NEXT_DESC=$(sed -n "s/.*New release '\([^']*\)'.*/\1/p" <<<"$out" | head -n1)
    NEXT_DESC="Ubuntu ${NEXT_DESC:-next release}"
    return 0
  fi
  log "do-release-upgrade reports: ${out//$'\n'/ | }"
  return 1
}

ubuntu_step() {
  log "Updating the current release first..."
  apt_refresh_current
  if [[ -e /var/run/reboot-required ]]; then
    warn "A reboot was already pending before the upgrade; continuing anyway."
  fi
  log "Running do-release-upgrade (non-interactive)..."
  local rc=0
  RELEASE_UPGRADER_NO_SCREEN=1 \
  DEBIAN_FRONTEND=noninteractive \
  APT_LISTCHANGES_FRONTEND=none \
  NEEDRESTART_SUSPEND=1 \
    do-release-upgrade -f DistUpgradeViewNonInteractive || rc=$?
  if (( rc != 0 )); then
    ubuntu_explain_failure
    die "do-release-upgrade failed (exit ${rc}). The reason should be in the lines above."
  fi
}

# The non-interactive upgrader prints almost nothing on failure; its real
# reason is in /var/log/dist-upgrade/main.log, so copy the useful part here.
ubuntu_explain_failure() {
  local f=/var/log/dist-upgrade/main.log
  if [[ -r "$f" ]]; then
    log "Last lines of ${f}:"
    tail -n 40 "$f" | sed 's/^/    | /'
    if grep -qi 'rabbitmq' "$f"; then
      log "HINT: RabbitMQ blocks the 22.04 -> 24.04 upgrade. See 'Known blockers' in the README."
    fi
  else
    warn "${f} not found; check /var/log/dist-upgrade/ manually."
  fi
}

# --------------------------------------------------------------------------- #
# Fedora
# --------------------------------------------------------------------------- #
fedora_is_dnf5() { [[ "$(readlink -f "$(command -v dnf)" 2>/dev/null)" == *dnf5* ]]; }

fedora_find_target() {
  local cur=$OS_VERSION_ID arch n latest="" list next
  [[ "$cur" =~ ^[0-9]+$ ]] || die "Cannot parse Fedora version '${cur}'."
  arch=$(uname -m)

  list=$(curl -fsSL --retry 3 -m 60 "${FEDORA_RELEASES}/" \
         | grep -oE 'href="[0-9]+/"' | grep -oE '[0-9]+' | sort -rn || true)
  for n in $list; do
    if curl -fsI -m 30 "${FEDORA_RELEASES}/${n}/Everything/${arch}/os/repodata/repomd.xml" >/dev/null 2>&1; then
      latest=$n
      break
    fi
  done
  [[ -n "$latest" ]] || die "Cannot determine the latest Fedora release for ${arch}."
  log "Fedora: installed ${cur}; latest stable is ${latest}."

  if (( cur >= latest )); then return 1; fi

  next=$((cur + FEDORA_MAX_JUMP))
  if (( next > latest )); then next=$latest; fi
  curl -fsI -m 30 "${FEDORA_RELEASES}/${next}/Everything/${arch}/os/repodata/repomd.xml" >/dev/null 2>&1 \
    || die "Fedora ${next} is not available on the mirrors for ${arch}."
  NEXT_VERSION="$next"
  NEXT_DESC="Fedora ${next}"
  if (( next < latest )); then NEXT_DESC+=" — intermediate hop; target is Fedora ${latest}"; fi
  return 0
}

fedora_step() {
  local extra=()
  log "Updating the current release first..."
  dnf -y upgrade --refresh
  if fedora_is_dnf5; then
    dnf -y install dnf5-plugins || true
  else
    dnf -y install dnf-plugin-system-upgrade
  fi

  log "Downloading Fedora ${NEXT_VERSION} packages (this takes a while)..."
  if ! dnf system-upgrade download -y --releasever="$NEXT_VERSION" --allowerasing; then
    warn "Download failed; retrying while skipping unavailable (third-party) repositories."
    if fedora_is_dnf5; then extra=(--skip-unavailable); else extra=(--setopt=skip_if_unavailable=True); fi
    dnf system-upgrade download -y --releasever="$NEXT_VERSION" --allowerasing "${extra[@]}"
  fi
}

fedora_reboot_cmd() {
  if dnf offline --help >/dev/null 2>&1; then
    dnf offline reboot
  else
    dnf system-upgrade reboot
  fi
}

# --------------------------------------------------------------------------- #
# Dispatch
# --------------------------------------------------------------------------- #
find_target() {
  case "$OS_ID" in
    debian) debian_find_target ;;
    ubuntu) ubuntu_find_target "$1" ;;
    fedora) fedora_find_target ;;
  esac
}

do_step() {
  case "$OS_ID" in
    debian) debian_step ;;
    ubuntu) ubuntu_step ;;
    fedora) fedora_step ;;
  esac
}

# --------------------------------------------------------------------------- #
# State, resume hook, reboot
# --------------------------------------------------------------------------- #
write_state() {
  mkdir -p "$STATE_DIR"
  cat >"$STATE_FILE" <<EOF
HOPS=${HOPS}
FROM_VERSION='${FROM_VERSION}'
MAX_HOPS=${MAX_HOPS}
EOF
}

install_resume_unit() {
  cat >"$RESUME_UNIT_PATH" <<EOF
[Unit]
Description=Resume automatic release upgrade (${PROG})
After=network-online.target
Wants=network-online.target
ConditionPathExists=${STATE_FILE}

[Service]
Type=oneshot
Environment=AUTO_UPGRADE_DETACHED=1
ExecStartPre=/bin/sleep 30
ExecStart=${INSTALL_PATH} --resume
TimeoutStartSec=infinity

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$RESUME_UNIT" >/dev/null 2>&1
}

trigger_reboot() {
  if (( NO_REBOOT )); then
    if [[ "$OS_ID" == fedora ]]; then
      log "Packages downloaded. --no-reboot given: run 'dnf offline reboot' (or 'dnf system-upgrade reboot') when ready."
    else
      log "Upgrade step finished. --no-reboot given: reboot manually to finish."
    fi
    cleanup_runtime
    exit 0
  fi
  log "Rebooting in 15 seconds to continue the upgrade..."
  sync
  sleep 15
  case "$OS_ID" in
    fedora) fedora_reboot_cmd ;;
    *)      systemctl reboot ;;
  esac
  sleep 600
  die "The reboot did not happen."
}

finalize() {
  if (( HOPS > 0 )); then
    log "Running final cleanup..."
    case "$OS_ID" in
      debian|ubuntu)
        apt_get update --allow-releaseinfo-change || warn "apt update failed"
        apt_get full-upgrade                      || warn "final full-upgrade failed"
        apt_get autoremove --purge                || warn "autoremove failed"
        apt_get clean                             || true
        ;;
      fedora)
        dnf -y upgrade --refresh                  || warn "final dnf upgrade failed"
        { dnf offline clean || dnf system-upgrade clean; } >/dev/null 2>&1 || true
        dnf clean packages >/dev/null 2>&1        || true
        ;;
    esac
    log "=============================================================="
    log "UPGRADE FINISHED: now running ${OS_PRETTY} after ${HOPS} hop(s)."
    if (( HOPS >= MAX_HOPS )); then
      log "Reached --max-hops (${MAX_HOPS}); run the script again if more releases are available."
    fi
    if [[ "$OS_ID" != fedora ]]; then
      log "Third-party APT repositories were disabled/moved during the upgrade."
      log "Review ${BACKUP_ROOT}, /etc/apt/sources.list.d/ and re-enable those that support the new release."
    fi
    [[ -e /var/run/reboot-required ]] && log "A reboot is recommended to load the newest kernel."
    log "=============================================================="
  else
    log "System is already on the latest release; nothing to do."
  fi
  unquiesce
  cleanup_runtime
}

# --------------------------------------------------------------------------- #
# Worker (runs detached, or after a reboot via the resume unit)
# --------------------------------------------------------------------------- #
worker() {
  mkdir -p "$(dirname "$LOG_FILE")"
  touch "$LOG_FILE"; chmod 640 "$LOG_FILE"
  exec > >(tee -a "$LOG_FILE") 2>&1

  exec 9>"$LOCK_FILE"
  flock -n 9 || die "Another ${PROG} instance is already running."

  WORKER_ACTIVE=1
  trap 'on_err $? $LINENO "$BASH_COMMAND"' ERR

  detect_os
  check_supported

  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$STATE_FILE"
  fi

  if (( RESUME )); then
    if [[ ! -f "$STATE_FILE" ]]; then
      log "Resume requested but there is no state; nothing to do."
      cleanup_runtime
      exit 0
    fi
    log "Resumed after reboot. Now running: ${OS_PRETTY}"
    if [[ "$OS_VERSION_ID" == "$FROM_VERSION" ]]; then
      die "Still on version ${OS_VERSION_ID} after the reboot: the previous upgrade step did not complete. Check ${LOG_FILE}, /var/log/dist-upgrade/ (Ubuntu) or the dnf logs. Not retrying automatically."
    fi
  else
    if [[ -f "$STATE_FILE" ]]; then
      die "Leftover state from an earlier run found. Inspect the log, then run with --cleanup."
    fi
    log "Starting ${PROG}: ${OS_PRETTY}"
  fi

  quiesce
  install_temp_config
  if [[ "$OS_ID" == ubuntu ]]; then ubuntu_prepare; fi

  if (( HOPS >= MAX_HOPS )); then
    log "Maximum number of hops (${MAX_HOPS}) reached."
    finalize
    exit 0
  fi

  if ! find_target real; then
    finalize
    exit 0
  fi

  check_known_blockers
  preflight

  HOPS=$((HOPS + 1))
  FROM_VERSION="$OS_VERSION_ID"
  write_state
  if (( ! NO_REBOOT )); then install_resume_unit; fi

  log "=== Hop ${HOPS}: ${OS_VERSION_ID} -> ${NEXT_DESC} ==="
  do_step
  log "Upgrade step completed."
  trigger_reboot
}

# --------------------------------------------------------------------------- #
# Launcher
# --------------------------------------------------------------------------- #
parse_args() {
  while (( $# )); do
    case "$1" in
      -y|--yes)      ASSUME_YES=1 ;;
      -n|--dry-run)  DRY_RUN=1 ;;
      --no-reboot)   NO_REBOOT=1 ;;
      --foreground)  FOREGROUND=1 ;;
      --resume)      RESUME=1 ;;
      --cleanup)     CLEANUP=1 ;;
      --max-hops)    MAX_HOPS=${2:?--max-hops needs a number}; shift ;;
      -h|--help)     usage; exit 0 ;;
      *)             echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
  done
  [[ "$MAX_HOPS" =~ ^[0-9]+$ ]] || { echo "--max-hops must be a number" >&2; exit 2; }
}

main() {
  parse_args "$@"
  [[ $EUID -eq 0 ]] || { echo "Run as root (sudo)." >&2; exit 1; }

  if (( CLEANUP )); then
    cleanup_runtime
    log "Leftover resume unit, state and temporary configs removed."
    exit 0
  fi

  # Started by systemd (detached run or resume after reboot)
  if [[ "${AUTO_UPGRADE_DETACHED:-0}" == 1 ]]; then
    worker
    exit 0
  fi

  # ---- interactive launcher ----
  detect_os
  check_supported
  log "Detected: ${OS_PRETTY}"

  if ! find_target plan; then
    log "Already on the latest release for this distribution. Nothing to do."
    exit 0
  fi
  log "Planned: ${OS_VERSION_ID} -> ${NEXT_DESC}"
  check_known_blockers

  if (( DRY_RUN )); then
    log "Dry run: no changes made."
    exit 0
  fi

  if [[ -f "$STATE_FILE" ]]; then
    die "Leftover state from an earlier run found. Inspect ${LOG_FILE}, then run with --cleanup."
  fi
  if systemctl is-active --quiet "${RUN_UNIT}.service" 2>/dev/null; then
    die "An upgrade is already running (${RUN_UNIT}.service)."
  fi

  if (( ! ASSUME_YES )); then
    if [[ -t 0 ]]; then
      local ans
      read -r -p "This upgrades the OS and reboots the server automatically (possibly several times). Type YES to continue: " ans
      [[ "$ans" == YES ]] || { log "Aborted."; exit 1; }
    else
      die "Not running on a terminal: pass --yes to confirm."
    fi
  fi

  local self
  self=$(readlink -f "${BASH_SOURCE[0]}")
  if [[ "$self" != "$INSTALL_PATH" ]]; then
    install -m 0755 "$self" "$INSTALL_PATH"
  fi

  local args=(--yes --max-hops "$MAX_HOPS")
  if (( NO_REBOOT )); then args+=(--no-reboot); fi

  if (( FOREGROUND )); then
    AUTO_UPGRADE_DETACHED=1 "$INSTALL_PATH" "${args[@]}"
    exit $?
  fi

  systemd-run --unit="$RUN_UNIT" --description="${PROG} release upgrade" --collect \
    --setenv=AUTO_UPGRADE_DETACHED=1 "$INSTALL_PATH" "${args[@]}"
  log "Upgrade started in the background (systemd unit ${RUN_UNIT})."
  log "The server will reboot by itself, possibly several times. Safe to disconnect."
  log "Follow progress with:  tail -f ${LOG_FILE}"
}

main "$@"
