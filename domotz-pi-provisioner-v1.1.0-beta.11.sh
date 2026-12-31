#!/usr/bin/env bash
# Domotz Pi Provisioner v1.1.0-beta.11 (field-test candidate)
# License: MIT. Review before running as root.
set -u
set -o pipefail
DOMOTZ_CONSOLE_TTY=false
[[ -t 1 ]] && DOMOTZ_CONSOLE_TTY=true
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin; export PATH
umask 027
SCRIPT_VERSION=1.1.0-beta.11
SNAP=domotzpro-agent-publicstore
MODE=''; MIGRATE=false; VLANS=false; ACTION=provision
RESTART_DOMOTZ=${RESTART_DOMOTZ:-auto}
REBOOT_TIME=${REBOOT_TIME:-02:00}
ROLLBACK_SECONDS=${ROLLBACK_SECONDS:-300}
DYNAVLAN_VERSION=${DYNAVLAN_VERSION:-v0.3.0}
LOGDIR=/var/log/domotz-pi-provisioner
STATEDIR=/var/lib/domotz-pi-provisioner
MIGDIR=$STATEDIR/network-migration
LOG=$LOGDIR/setup.log
BACKUP=/var/backups/domotz-pi-provisioner
LAUNCHER=/usr/local/sbin/domotz-pi-provisioner
STATE=$MIGDIR/state
ARCHIVE=$MIGDIR/network-backup.tar.gz
ROLLBACK=/usr/local/sbin/domotz-network-rollback
NETPLAN=/etc/netplan/01-domotz-uplink.yaml
ERRORS=0; WARNINGS=0; INSTALLED=false; EXISTING=false; RESTARTED=false
DYNAVLAN_ACTIVATION='not-configured'; VLAN_MAX_SELECTED=1000; NETWORK_STAGE='not-requested'
WEBUI=''; PENDING_BEFORE=0; PENDING_AFTER=0; REBOOT_REQUIRED=false
# Console colors use the original terminal state captured before tee redirection.
# ANSI sequences may also appear in the persistent log during interactive runs.
if [[ "${DOMOTZ_CONSOLE_TTY:-false}" == true && "${NO_COLOR:-}" == "" && "${TERM:-dumb}" != dumb ]]; then
  GREEN=$'\033[0;32m'; BLUE=$'\033[0;34m'; YELLOW=$'\033[1;33m'
  RED=$'\033[0;31m'; BOLD=$'\033[1m'; RESET=$'\033[0m'
else
  GREEN=''; BLUE=''; YELLOW=''; RED=''; BOLD=''; RESET=''
fi
pass(){ printf '%b[PASS]%b %s\n' "$GREEN" "$RESET" "$*"; }
info(){ printf '%b[INFO]%b %s\n' "$BLUE" "$RESET" "$*"; }
warn(){ WARNINGS=$((WARNINGS+1)); printf '%b[WARN]%b %s\n' "$YELLOW" "$RESET" "$*"; }
fail(){ ERRORS=$((ERRORS+1)); printf '%b[FAIL]%b %s\n' "$RED" "$RESET" "$*"; }
section(){ printf '\n%b==============================================================================\n%s\n==============================================================================%b\n' "$BOLD" "$*" "$RESET"; }
reject_link(){ [[ ! -L "$1" ]] || { fail "Refusing symlink destination: $1"; exit 1; }; }
backup_once(){ local f=$1 target; [[ -f "$f" ]] || return 0; target="$BACKUP/$(tr / _ <<<"${f#/}").original"; reject_link "$target"; [[ -e "$target" ]] || cp -a "$f" "$target"; }
help(){ cat <<'HELP'
Usage: sudo ./domotz-pi-provisioner-v1.1.0-beta.11.sh [--yolo] [--migrate-network] [--discover-vlans]
       sudo ./domotz-pi-provisioner-v1.1.0-beta.11.sh --commit-network-migration
       sudo ./domotz-pi-provisioner-v1.1.0-beta.11.sh --rollback-network-migration
Normal runs preserve existing network configuration. Migration and VLAN application are opt-in.
Beta: dynavlan installer is downloaded from GitHub without a checksum; review before use.
HELP
}
while (($#)); do
 case "$1" in
  --yolo) MODE=yolo;;
  --migrate-network) MIGRATE=true;;
  --discover-vlans) VLANS=true;;
  --commit-network-migration) ACTION=commit;;
  --rollback-network-migration) ACTION=rollback;;
  -h|--help) help; exit 0;;
  *) echo "Unknown option: $1"; exit 2;;
 esac
 shift
done
[[ $EUID -eq 0 ]] || { echo 'Run as root with sudo.'; exit 1; }
[[ "$RESTART_DOMOTZ" == auto || "$RESTART_DOMOTZ" == true || "$RESTART_DOMOTZ" == false ]] || exit 2
[[ "$REBOOT_TIME" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || exit 2
[[ "$ROLLBACK_SECONDS" =~ ^[0-9]+$ ]] && ((ROLLBACK_SECONDS>=180 && ROLLBACK_SECONDS<=1800)) || { echo 'ROLLBACK_SECONDS must be 180-1800'; exit 2; }
for d in "$LOGDIR" "$STATEDIR" "$BACKUP" "$MIGDIR"; do reject_link "$d"; install -d -o root -g root -m 0700 "$d"; done
reject_link "$LOG"
touch "$LOG"; chmod 0600 "$LOG"
exec 9>/run/lock/domotz-pi-provisioner.lock
flock -n 9 || { echo 'Another provisioner is running.'; exit 1; }
exec > >(tee -a "$LOG") 2>&1
# Persistent rollback is an independent executable and systemd timer; it does not
# depend on the SSH session or this script continuing to run.
write_rollback(){
 reject_link "$ROLLBACK"
 cat >"$ROLLBACK" <<'RB'
#!/usr/bin/env bash
set -u
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
STATE=/var/lib/domotz-pi-provisioner/network-migration/state
ARCHIVE=/var/lib/domotz-pi-provisioner/network-migration/network-backup.tar.gz
exec >>/var/log/domotz-pi-provisioner/setup.log 2>&1
[[ -r "$STATE" ]] || exit 1
. "$STATE"
[[ "${PENDING:-false}" == true ]] || exit 0
tar -tzf "$ARCHIVE" >/dev/null || exit 1
rm -f /etc/netplan/01-domotz-uplink.yaml
tar -xzf "$ARCHIVE" -C / || exit 1
systemctl enable NetworkManager.service >/dev/null 2>&1 || true
systemctl disable --now systemd-networkd.service systemd-networkd.socket >/dev/null 2>&1 || true
systemctl restart NetworkManager.service || exit 1
sleep 10
systemctl is-active --quiet NetworkManager || exit 1
ping -c 2 -W 2 "$GW" >/dev/null 2>&1 || exit 1
sed -i 's/^PENDING=.*/PENDING=false/' "$STATE"
systemctl disable --now domotz-network-rollback.timer >/dev/null 2>&1 || true
echo '[PASS] Network rollback completed.'
RB
 chmod 0700 "$ROLLBACK"
}
rollback_now(){ [[ -x "$ROLLBACK" ]] || { fail 'Rollback executable missing.'; return 1; }; "$ROLLBACK"; }
commit_now(){
 [[ -r "$STATE" ]] || { fail 'No pending migration.'; return 1; }
 . "$STATE"
 [[ "${PENDING:-false}" == true ]] || { fail 'No pending migration.'; return 1; }
 (( $(date +%s) < DEADLINE )) || { fail 'Rollback deadline expired.'; return 1; }
 systemctl is-active --quiet systemd-networkd || return 1
 ping -c 2 -W 2 "$GW" >/dev/null 2>&1 || return 1
 getent hosts portal.domotz.com >/dev/null || return 1
 curl -fsSIL --max-time 15 https://portal.domotz.com/ >/dev/null || return 1
 systemctl disable --now domotz-network-rollback.timer >/dev/null 2>&1 || return 1
 sed -i 's/^PENDING=.*/PENDING=false/' "$STATE"
 pass 'Migration committed and rollback timer canceled.'
}
if [[ "$ACTION" == rollback ]]; then rollback_now; exit $?; fi
if [[ "$ACTION" == commit ]]; then commit_now; exit $?; fi
if [[ -r "$STATE" ]] && grep -qx 'PENDING=true' "$STATE"; then
 fail 'A network migration is pending. Commit or roll back before running provisioning again.'; exit 1
fi
if [[ -z "$MODE" ]]; then
 [[ -t 0 ]] || { echo 'Use a terminal or --yolo.'; exit 2; }
 echo '1) Interactive  2) YOLO'
 read -r -p 'Mode [1/2]: ' answer
 case "$answer" in 1) MODE=interactive;; 2) MODE=yolo;; *) exit 2;; esac
fi
section "DOMOTZ PI PROVISIONER $SCRIPT_VERSION"
info "Mode: $MODE"
reject_link "$LAUNCHER"
[[ "$(readlink -f "$0")" == "$(readlink -f "$LAUNCHER" 2>/dev/null)" ]] || install -o root -g root -m 0755 "$0" "$LAUNCHER"
section 'SYSTEM AND PACKAGE PREFLIGHT'
[[ -r /etc/os-release ]] && . /etc/os-release
[[ "${ID:-}" == debian || "${ID:-}" == raspbian ]] || warn 'OS is not identified as Debian/Raspbian.'
info "OS: ${PRETTY_NAME:-unknown}; architecture: $(dpkg --print-architecture)"
install -d -o root -g systemd-journal -m 2755 /var/log/journal
systemd-tmpfiles --create --prefix /var/log/journal >/dev/null 2>&1 || warn 'Persistent journal permissions check failed.'
journalctl --flush >/dev/null 2>&1 || warn 'Persistent journal flush failed.'
getent hosts deb.debian.org >/dev/null || { fail 'DNS failed.'; exit 1; }
[[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == yes ]] || warn 'Clock synchronization not confirmed.'
[[ -z "$(dpkg --audit)" ]] || { fail 'dpkg audit failed.'; exit 1; }
apt-get check >/dev/null || { fail 'APT dependencies invalid.'; exit 1; }
apt-get update || { fail 'APT update failed.'; exit 1; }
PENDING_BEFORE="$(apt list --upgradable 2>/dev/null | awk 'NR>1{n++}END{print n+0}')"
FREE_MB="$(df -Pk / | awk 'NR==2{print int($4/1024)}')"
((FREE_MB>=2048)) || { fail 'Less than 2048 MiB free on root.'; exit 1; }
PLAN=$LOGDIR/full-upgrade-plan.log
reject_link "$PLAN"
apt-get --simulate full-upgrade >"$PLAN" 2>&1 || { fail 'Full-upgrade simulation failed.'; exit 1; }
REMOVALS="$(grep -c '^Remv ' "$PLAN" || true)"
if ((REMOVALS)); then
 grep '^Remv ' "$PLAN"
 if [[ "$MODE" == interactive ]]; then read -r -p 'Approve proposed package removals? [y/N]: ' answer; [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]] || exit 1; fi
fi
section 'SYSTEM UPDATE'
if ((PENDING_BEFORE)); then
 DEBIAN_FRONTEND=noninteractive apt-get -y -o Dpkg::Options::='--force-confold' full-upgrade || { fail 'Full upgrade failed.'; exit 1; }
fi
PENDING_AFTER="$(apt list --upgradable 2>/dev/null | awk 'NR>1{n++}END{print n+0}')"
((PENDING_AFTER==0)) && pass 'No pending updates.' || warn "$PENDING_AFTER updates remain."
# One 15-second retry window, measured against a monotonic uptime clock.
# Animation consumes that window; it never adds a second waiting period.
snap_retry_animation(){
 local start now elapsed remaining position left gap frame=0 uptime fractional
 read -r uptime _ < /proc/uptime
 start=${uptime%%.*}
 if [[ "$DOMOTZ_CONSOLE_TTY" != true || ! -w /dev/tty ]]; then
  sleep 15
  return
 fi
 while true; do
  read -r uptime _ < /proc/uptime
  now=${uptime%%.*}
  elapsed=$((now-start))
  ((elapsed >= 15)) && break
  remaining=$((15-elapsed))
  position=$((frame % 16))
  printf -v left '%*s' "$position" ''
  printf -v gap '%*s' "$((15-position))" ''
  if ((position < 15)); then
   printf '\r%-85s' "  ${left}~~~~:>${gap}@   Snapcraft retry in ${remaining}s" > /dev/tty
  else
   printf '\r%-85s' "  ${left}~~~~:> *nom*   Snapcraft retry in ${remaining}s" > /dev/tty
  fi
  frame=$((frame+1))
  sleep 0.25
 done
 printf '\r%-85s\r' ' ' > /dev/tty
}

section 'DOMOTZ INSTALLATION'
DEBIAN_FRONTEND=noninteractive apt-get install -y snapd unattended-upgrades ca-certificates curl || { fail 'Package installation failed.'; exit 1; }
systemctl enable --now snapd.socket >/dev/null || { fail 'snapd socket unavailable.'; exit 1; }
[[ -e /snap || ! -d /var/lib/snapd/snap ]] || ln -s /var/lib/snapd/snap /snap
if snap list "$SNAP" >/dev/null 2>&1; then EXISTING=true; pass 'Existing Domotz preserved.'; else
 timeout 180 snap wait system seed.loaded || { fail 'snapd did not finish seeding within 180 seconds.'; exit 1; }
 # Capture snap output so transient initialization errors can be explained
 # without hiding the original Snapcraft diagnostic from the log.
 snap_attempt_log="$LOGDIR/snap-install-attempt.log"
 reject_link "$snap_attempt_log"
 snap_recovered=false
 for attempt in 1 2 3; do
  if snap install "$SNAP" >"$snap_attempt_log" 2>&1; then
   cat "$snap_attempt_log"
   INSTALLED=true
   if [[ "$snap_recovered" == true ]]; then
    pass 'Domotz installed successfully after Snapd completed initialization/recovery.'
    pass 'Initial Snapcraft communication issue resolved automatically.'
   fi
   break
  fi
  cat "$snap_attempt_log"
  if snap list "$SNAP" >/dev/null 2>&1; then
   EXISTING=true
   pass 'Domotz installation was completed despite the previous Snap command error.'
   break
  fi
  ((attempt==3)) && { fail 'Domotz installation failed after three attempts; review the Snapcraft output above.'; exit 1; }
  if grep -q 'context canceled' "$snap_attempt_log"; then
   snap_recovered=true
   info 'Snapcraft reported "context canceled" during initial installation.'
   info 'This has been a recoverable condition on freshly provisioned Pis while snapd initializes or restarts.'
   info 'The underlying cause is not confirmed; the installer will retry automatically.'
   info 'Waiting 15 seconds before retrying Domotz installation.'
  else
   warn "Snap installation attempt $attempt failed for another reason; retrying in 15 seconds."
  fi
  snap_retry_animation
  info 'Retry countdown complete. Starting next Snapcraft installation attempt now.'
 done
 rm -f "$snap_attempt_log"
fi
for iface in firewall-control network-observe raw-usb shutdown system-observe; do
 plug="$SNAP:$iface"
 snap connections "$SNAP" 2>/dev/null | awk -v p="$plug" '$2==p&&$3!="-"{ok=1}END{exit !ok}' || snap connect "$plug" || fail "Unable to connect $plug"
done
reject_link /etc/modules
touch /etc/modules
grep -Eq '^[[:space:]]*tun([[:space:]]*#.*)?$' /etc/modules || echo tun >>/etc/modules
modprobe tun || fail 'TUN module unavailable.'
[[ -c /dev/net/tun ]] || warn '/dev/net/tun unavailable.'
if [[ "$INSTALLED" == true || "$RESTART_DOMOTZ" == true ]]; then snap restart "$SNAP" && RESTARTED=true || fail 'Domotz restart failed.'; else pass 'Existing Domotz restart skipped.'; fi
snap services "$SNAP" 2>/dev/null | awk 'NR>1&&$3=="active"{ok=1}END{exit !ok}' || fail 'Domotz service not active.'
section 'WEBUI DETECTION'
LAN_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++)if($i=="src"){print $(i+1);exit}}')"
for n in 1 2 3 4 5 6; do
 # Only accept port 3000 when owned by a Domotz process, then verify HTTP.
 if ss -lntpH 2>/dev/null | grep -E ':3000[[:space:]].*domotz_node' >/dev/null; then
  CODE="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:3000/ 2>/dev/null || true)"
  if [[ "$CODE" =~ ^[234][0-9][0-9]$ ]]; then WEBUI="http://${LAN_IP:-127.0.0.1}:3000"; break; fi
 fi
 [[ "$INSTALLED" == true ]] || break
 sleep 5
done
[[ -n "$WEBUI" ]] && pass "Domotz WebUI: $WEBUI" || info 'Domotz WebUI not detected; service validation is independent.'
section 'AUTOMATIC UPDATE POLICY'
AUTO=/etc/apt/apt.conf.d/20auto-upgrades
LOCAL=/etc/apt/apt.conf.d/52-domotz-pi-provisioner
reject_link "$AUTO"; reject_link "$LOCAL"
backup_once "$AUTO"; backup_once "$LOCAL"
cat >"$AUTO" <<'APT'
APT::Periodic::Enable "1";
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
APT
cat >"$LOCAL" <<APT
#clear Unattended-Upgrade::Origins-Pattern;
Unattended-Upgrade::Origins-Pattern {
 "origin=Debian,codename=\${distro_codename},label=Debian";
 "origin=Debian,codename=\${distro_codename}-updates";
 "origin=Debian,codename=\${distro_codename},label=Debian-Security";
 "origin=Debian,codename=\${distro_codename}-security,label=Debian-Security";
 "origin=Raspberry Pi Foundation";
};
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-WithUsers "false";
Unattended-Upgrade::Automatic-Reboot-Time "$REBOOT_TIME";
APT
chmod 0644 "$AUTO" "$LOCAL"
apt-config dump >/dev/null || fail 'APT policy parsing failed.'
apt-config dump >/dev/null && pass 'Automatic update policy syntax validated.' || fail 'APT policy parsing failed.'
for timer in apt-daily.timer apt-daily-upgrade.timer; do
 systemctl enable --now "$timer" >/dev/null && pass "$timer enabled." || fail "Cannot enable $timer"
done
info "Unattended upgrades enabled; automatic reboot time: $REBOOT_TIME (local), only without logged-in users."
# The migration is opt-in and limited to a straightforward DHCP uplink. Do not
# attempt to infer how to migrate complex or static network configurations.
network_migration(){
 section 'OPTIONAL NETWORK MIGRATION'
 # Install netplan prerequisite before changing the network (beta.4 behavior).
 if ! command -v netplan >/dev/null; then
  DEBIAN_FRONTEND=noninteractive apt-get install -y netplan.io || { fail 'netplan.io prerequisite installation failed.'; return 1; }
 fi
 for c in nmcli netplan networkctl ping sshd ss; do command -v "$c" >/dev/null || { fail "Missing $c; no network changes made."; return 1; }; done
 systemctl is-active --quiet NetworkManager || { NETWORK_STAGE='already-networkd-or-other'; info 'NetworkManager not active; migration not required.'; return 0; }
 local iface gw ipaddr uuid method mac port answer deadline
 iface="$(ip -4 route show default | awk 'NR==1{for(i=1;i<=NF;i++)if($i=="dev"){print $(i+1);exit}}')"
 gw="$(ip -4 route show default | awk 'NR==1{for(i=1;i<=NF;i++)if($i=="via"){print $(i+1);exit}}')"
 ipaddr="$(ip -4 route get "$gw" 2>/dev/null | awk '{for(i=1;i<=NF;i++)if($i=="src"){print $(i+1);exit}}')"
 uuid="$(nmcli -t -f UUID,DEVICE connection show --active | awk -F: -v d="$iface" '$2==d{print $1;exit}')"
 method="$(nmcli -g ipv4.method connection show "$uuid" 2>/dev/null || true)"
 mac="$(cat "/sys/class/net/$iface/address" 2>/dev/null || true)"
 [[ -n "$iface" && -n "$gw" && -n "$ipaddr" && -n "$uuid" && -n "$mac" && "$method" == auto ]] || { fail 'Migration requires a verified DHCP management connection; no changes made.'; return 1; }
 sshd -t || { fail 'SSH configuration invalid.'; return 1; }
 port="$(ss -lntpH | awk '/sshd|"ssh"/{split($4,a,":");print a[length(a)]}' | sort -nu | head -1)"
 [[ "$port" =~ ^[0-9]+$ ]] || { fail 'Cannot discover SSH listener; no changes made.'; return 1; }
 ping -c 2 -W 2 "$gw" >/dev/null 2>&1 || return 1
 getent hosts portal.domotz.com >/dev/null || return 1
 curl -fsSIL --max-time 15 https://portal.domotz.com/ >/dev/null || return 1
 info "Management: $iface $ipaddr via $gw, SSH port $port, MAC $mac"
 if [[ "$MODE" == interactive ]]; then
  read -r -p 'Migrate to systemd-networkd with automatic rollback? [y/N]: ' answer
  [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]] || { info 'Migration declined.'; return 0; }
 fi
 # Never erase existing Netplan definitions. Back up before applying changes.
 [[ ! -e "$NETPLAN" ]] || { fail 'Provisioner Netplan destination exists; refusing overwrite.'; return 1; }
 reject_link "$ARCHIVE"; reject_link "$STATE"
 tar -czf "$ARCHIVE" --ignore-failed-read /etc/netplan /etc/NetworkManager/system-connections /etc/systemd/network || return 1
 tar -tzf "$ARCHIVE" >/dev/null || return 1
 chmod 0600 "$ARCHIVE"
 deadline=$(( $(date +%s) + ROLLBACK_SECONDS ))
 printf "PENDING=true\nDEADLINE=%s\nGW='%s'\n" "$deadline" "$gw" >"$STATE"; chmod 0600 "$STATE"
 write_rollback
 cat >/etc/systemd/system/domotz-network-rollback.service <<UNIT
[Unit]
Description=Rollback uncommitted Domotz network migration
[Service]
Type=oneshot
ExecStart=$ROLLBACK
UNIT
 cat >/etc/systemd/system/domotz-network-rollback.timer <<UNIT
[Unit]
Description=Persistent network migration rollback deadline
[Timer]
OnCalendar=$(date -d "@$deadline" '+%Y-%m-%d %H:%M:%S')
Persistent=true
Unit=domotz-network-rollback.service
[Install]
WantedBy=timers.target
UNIT
 systemctl daemon-reload
 systemctl enable --now domotz-network-rollback.timer >/dev/null || { fail 'Rollback timer could not be armed; no network changes made.'; return 1; }
 systemctl is-active --quiet domotz-network-rollback.timer || return 1
 cat >"$NETPLAN" <<NETPLAN
network:
  version: 2
  renderer: networkd
  ethernets:
    $iface:
      dhcp4: true
      dhcp6: true
      dhcp-identifier: mac
NETPLAN
 chmod 0600 "$NETPLAN"
 # The Raspberry Pi NetworkManager Netplan file may ship with broad permissions.
 # Correct this known warning before generating networkd configuration.
 if [[ -f /lib/netplan/00-network-manager-all.yaml ]]; then
  chmod 0600 /lib/netplan/00-network-manager-all.yaml || {
   fail 'Unable to secure NetworkManager Netplan configuration; rollback remains armed.'
   return 1
  }
  pass 'NetworkManager Netplan permissions set to 0600.'
 fi
 netplan generate || { fail 'Netplan generation failed; rollback remains armed.'; return 1; }
 systemctl enable systemd-networkd.service >/dev/null || return 1
 systemctl disable --now NetworkManager.service >/dev/null 2>&1 || true
 systemctl start systemd-networkd.service || return 1
 netplan apply || { fail 'Netplan apply failed; rollback remains armed.'; return 1; }
 sleep 12
 systemctl is-active --quiet systemd-networkd && ping -c 2 -W 2 "$gw" >/dev/null 2>&1 && getent hosts portal.domotz.com >/dev/null && curl -fsSIL --max-time 15 https://portal.domotz.com/ >/dev/null || { fail 'Migration validation failed; rollback remains armed.'; return 1; }
 ss -lntpH | grep -Eq ":$port[[:space:]].*(sshd|\"ssh\")" || { fail 'Original SSH listener missing; rollback remains armed.'; return 1; }
 if [[ "$MODE" == yolo ]]; then commit_now; else
  section 'NETWORK MIGRATION VALIDATION PASSED'
  pass 'Management network, gateway, DNS, Domotz HTTPS, and SSH listener checks passed.'
  info 'If you are seeing this over SSH, your current management session survived the migration.'
  info 'Selecting YES is normally appropriate if the connection and other services are working as expected.'
  info 'Press Y to keep the configuration, N to restore the previous configuration. Enter alone does not confirm.'
  info 'No answer will leave automatic rollback armed until the deadline.'
  info "Automatic rollback deadline: $(date -d "@$deadline" '+%B %-d, %Y at %-I:%M:%S %p %Z')"
  # Poll once per second. Do not reset the systemd timer or accept an
  # empty response. The timer operates independently if SSH disconnects.
  while true; do
   remaining=$((deadline-$(date +%s)))
   if ((remaining<=0)); then
    printf '\n'
    fail 'Confirmation window expired. Automatic rollback remains armed.'
    return 1
   fi
   printf '\rTime Remaining: %02d:%02d | Keep New Network Configuration? [Y/N]: ' "$((remaining/60))" "$((remaining%60))"
   response=''
   if IFS= read -r -s -n 1 -t 1 response; then
    case "$response" in
     y|Y)
      printf '\n'
      commit_now || { fail 'Commit validation failed; rollback remains armed.'; return 1; }
      break
      ;;
     n|N)
      printf '\n'
      rollback_now || { fail 'Manual rollback failed; inspect network rollback logs.'; return 1; }
      return 1
      ;;
     *) ;; # Enter or other input is not approval.
    esac
   fi
  done
 fi
}
# Beta.4 VLAN range and staging workflows with beta.6 installation reliability fixes.
choose_vlan_max(){
 local value
 section 'VLAN DISCOVERY RANGE'
 while true; do
  read -r -p 'Maximum VLAN ID [1-4094, default 1000]: ' value
  value=${value:-1000}
  if [[ "$value" =~ ^[0-9]+$ ]] && ((10#$value>=1 && 10#$value<=4094)); then VLAN_MAX_SELECTED=$((10#$value)); break; fi
  warn 'Enter a whole number from 1 through 4094.'
 done
 reject_link /etc/dynavlan.conf
 if grep -qE '^[#[:space:]]*VLAN_MIN=' /etc/dynavlan.conf; then
  sed -Ei 's|^[#[:space:]]*VLAN_MIN=.*|VLAN_MIN=1|' /etc/dynavlan.conf
 else printf '\nVLAN_MIN=1\n' >>/etc/dynavlan.conf; fi
 if grep -qE '^[#[:space:]]*VLAN_MAX=' /etc/dynavlan.conf; then
  sed -Ei "s|^[#[:space:]]*VLAN_MAX=.*|VLAN_MAX=$VLAN_MAX_SELECTED|" /etc/dynavlan.conf
 else printf 'VLAN_MAX=%s\n' "$VLAN_MAX_SELECTED" >>/etc/dynavlan.conf; fi
 pass "VLAN discovery range: 1-$VLAN_MAX_SELECTED"
}
write_dynavlan_activator(){
 local script=/usr/local/sbin/domotz-dynavlan-activate
 reject_link "$script"
 cat >"$script" <<'ACT'
#!/usr/bin/env bash
set -u
set -o pipefail
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
exec >>/var/log/domotz-pi-provisioner/setup.log 2>&1
OUT=/var/log/domotz-pi-provisioner/dynavlan-scheduled-dry-run.log
dynavlan --dry-run >"$OUT" 2>&1 || { cat "$OUT"; exit 1; }
cat "$OUT"
grep -q 'validate:[[:space:]]*OK' "$OUT" || exit 1
dynavlan --boot || exit 1
dynavlan --status || exit 1
systemctl enable --now dynavlan.timer || exit 1
systemctl disable --now domotz-dynavlan-activate.timer >/dev/null 2>&1 || true
systemctl disable domotz-dynavlan-activate.service >/dev/null 2>&1 || true
echo '[PASS] Scheduled dynavlan activation completed.'
ACT
 chmod 0755 "$script"
 cat >/etc/systemd/system/domotz-dynavlan-activate.service <<UNIT
[Unit]
Description=Activate dynavlan for Domotz Collector
Wants=network-online.target
After=network-online.target
[Service]
Type=oneshot
ExecStart=$script
[Install]
WantedBy=multi-user.target
UNIT
 systemctl daemon-reload
}
schedule_dynavlan_next_boot(){
 write_dynavlan_activator
 # The upstream installer enables dynavlan.service by default. Disable both
 # upstream boot/rescan triggers until our one-time activation has completed.
 systemctl disable --now dynavlan.service dynavlan.timer >/dev/null 2>&1 || return 1
 systemctl disable --now domotz-dynavlan-activate.timer >/dev/null 2>&1 || true
 systemctl enable domotz-dynavlan-activate.service >/dev/null || return 1
 systemctl is-enabled --quiet dynavlan.service && { fail 'Competing dynavlan boot service remains enabled.'; return 1; }
 systemctl is-enabled --quiet domotz-dynavlan-activate.service || return 1
 DYNAVLAN_ACTIVATION='next-boot'
 pass 'Dynavlan activation scheduled for next boot (attended recovery recommended).'
}
schedule_dynavlan_datetime(){
 local d t when
 while true; do
  read -r -p 'Activation date [YYYY-MM-DD]: ' d
  read -r -p 'Activation time [HH:MM, 24-hour]: ' t
  [[ "$d" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ && "$t" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { warn 'Invalid date/time format.'; continue; }
  when="$d $t"
  date -d "$when" >/dev/null 2>&1 && (( $(date -d "$when" +%s) > $(date +%s) )) && break
  warn 'Choose a valid future local date and time.'
 done
 write_dynavlan_activator
 cat >/etc/systemd/system/domotz-dynavlan-activate.timer <<UNIT
[Unit]
Description=Scheduled dynavlan activation
[Timer]
OnCalendar=$when
Persistent=true
Unit=domotz-dynavlan-activate.service
[Install]
WantedBy=timers.target
UNIT
 systemctl daemon-reload
 systemctl disable --now dynavlan.service dynavlan.timer >/dev/null 2>&1 || return 1
 systemctl disable domotz-dynavlan-activate.service >/dev/null 2>&1 || true
 systemctl enable --now domotz-dynavlan-activate.timer >/dev/null || return 1
 systemctl is-enabled --quiet dynavlan.service && { fail 'Competing dynavlan boot service remains enabled.'; return 1; }
 DYNAVLAN_ACTIVATION="scheduled:$when"
 pass "Dynavlan activation scheduled for $when local time."
}
leave_dynavlan_disabled(){
 systemctl disable --now dynavlan.service dynavlan.timer domotz-dynavlan-activate.service domotz-dynavlan-activate.timer >/dev/null 2>&1 || true
 DYNAVLAN_ACTIVATION='disabled'
 pass 'Dynavlan installed; automatic VLAN discovery disabled.'
}
apply_dynavlan_now(){
 local out=$LOGDIR/dynavlan-discovery.log
 info 'Previewing VLAN discovery without applying changes.'
 dynavlan --dry-run >"$out" 2>&1 || { cat "$out"; fail 'dynavlan dry run failed.'; return 1; }
 cat "$out"
 if grep -qE 'no trunks detected|no tagged VLANs detected' "$out"; then
  systemctl disable dynavlan.service >/dev/null 2>&1 || true
  systemctl enable --now dynavlan.timer >/dev/null || return 1
  DYNAVLAN_ACTIVATION='no-tagged-vlans'
  pass 'No tagged VLANs detected; automatic rescan timer enabled.'
  return 0
 fi
 grep -q 'validate:[[:space:]]*OK' "$out" || { fail 'dynavlan validation did not report OK.'; return 1; }
 if [[ "$MODE" == interactive ]]; then
  read -r -p 'Apply validated VLANs now? [y/N]: ' answer
  [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]] || { DYNAVLAN_ACTIVATION='preview-only'; return 0; }
 fi
 # Detached systemd worker survives an SSH interruption during VLAN apply.
 local worker=/usr/local/sbin/domotz-dynavlan-immediate-apply
 reject_link "$worker"
 cat >"$worker" <<'WORKER'
#!/usr/bin/env bash
set -u
set -o pipefail
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
exec >>/var/log/domotz-pi-provisioner/setup.log 2>&1
dynavlan --boot || exit 1
dynavlan --status || exit 1
systemctl enable --now dynavlan.timer || exit 1
echo '[PASS] Detached VLAN application completed.'
WORKER
 chmod 0755 "$worker"
 systemd-run --unit=domotz-dynavlan-immediate-apply "$worker" >/dev/null || return 1
 info 'VLAN application launched as an independent systemd service.'
 while systemctl is-active --quiet domotz-dynavlan-immediate-apply.service; do sleep 1; done
 systemctl show -p Result --value domotz-dynavlan-immediate-apply.service | grep -qx success || { fail 'VLAN application service failed.'; return 1; }
 DYNAVLAN_ACTIVATION='applied-now'
 pass 'VLAN application completed.'
}
dynavlan_stage(){
 section 'DYNAVLAN INSTALLATION AND STAGING'
 local installer=$STATEDIR/dynavlan-get.sh actual choice
 if ! command -v dynavlan >/dev/null; then
  # Beta-only: use the upstream GitHub installer without checksum enforcement.
  # This executes downloaded code as root; restore pinned verification for stable.
  warn 'Beta installer: downloading dynavlan from GitHub without checksum verification.'
  reject_link "$installer"
  curl -fsSL --retry 2 --connect-timeout 15 --max-time 90 \
    https://raw.githubusercontent.com/pereljon/dynavlan/main/get.sh -o "$installer" || {
      fail 'Unable to download dynavlan installer.'; return 1;
    }
  chmod 0700 "$installer"
  bash "$installer" "$DYNAVLAN_VERSION" || {
    fail 'dynavlan installer returned an error.'; return 1;
  }
 fi
 actual="$(dynavlan --version 2>/dev/null | awk 'NR==1{print $2}')"
 [[ "$actual" == "${DYNAVLAN_VERSION#v}" ]] || { fail "Dynavlan version mismatch: $actual"; return 1; }
 [[ -f /etc/dynavlan.conf ]] || { fail 'dynavlan configuration missing.'; return 1; }
 reject_link /etc/dynavlan.conf
 if grep -qE '^#?RESTART_SNAPS=' /etc/dynavlan.conf; then
  sed -Ei 's|^#?RESTART_SNAPS=.*|RESTART_SNAPS="domotzpro-agent-publicstore"|' /etc/dynavlan.conf
 else printf '\nRESTART_SNAPS="domotzpro-agent-publicstore"\n' >>/etc/dynavlan.conf; fi
 pass "Dynavlan $DYNAVLAN_VERSION installed and configured for Domotz."
 if [[ "$MODE" == yolo && "$VLANS" != true ]]; then
  info 'YOLO defaults to staging-safe disabled discovery.'
  leave_dynavlan_disabled; return
 fi
 if [[ "$VLANS" == true ]]; then
  if [[ "$MODE" == interactive ]]; then choose_vlan_max; fi
  apply_dynavlan_now; return
 fi
 echo 'Is this Pi currently on the network it will monitor?'
 echo ' 1) Yes, preview and optionally apply VLANs now'
 echo ' 2) No, activate on next boot'
 echo ' 3) Schedule activation for a future date/time'
 echo ' 4) Leave discovery disabled (default)'
 read -r -p 'Choice [1-4, default 4]: ' choice
 case "${choice:-4}" in
  1) choose_vlan_max; apply_dynavlan_now;;
  2) schedule_dynavlan_next_boot;;
  3) schedule_dynavlan_datetime;;
  4) leave_dynavlan_disabled;;
  *) warn 'Invalid selection; leaving discovery disabled.'; leave_dynavlan_disabled;;
 esac
}
section 'NETWORK MIGRATION DISCOVERY'
if systemctl is-active --quiet NetworkManager; then
 info 'NetworkManager detected; systemd-networkd migration is available.'
 if [[ "$MODE" == interactive && "$MIGRATE" != true ]]; then
  read -r -p 'Attempt network migration with rollback protection? [y/N]: ' answer
  if [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]; then
   MIGRATE=true
  else
   NETWORK_STAGE='deferred-by-operator'
   pass 'Network migration deferred; current network configuration preserved.'
  fi
 elif [[ "$MODE" == yolo && "$MIGRATE" != true ]]; then
  NETWORK_STAGE='deferred-in-yolo'
  info 'YOLO: network migration requires --migrate-network.'
 fi
else
 NETWORK_STAGE='not-required'
 pass 'NetworkManager not active; no migration required.'
fi
if [[ "$MIGRATE" == true ]]; then
 NETWORK_STAGE='in-progress'
 network_migration || {
  NETWORK_STAGE='failed-or-rollback-pending'
  fail 'Network migration failed; check the rollback timer and logs before proceeding.'
  exit 1
 }
 NETWORK_STAGE='validated-or-skipped'
 pass 'Network migration stage completed.'
fi

section 'DYNAVLAN WORKFLOW'
if [[ "$MODE" == interactive ]]; then
 read -r -p 'Install/configure dynavlan and choose VLAN staging options? [Y/n]: ' answer
 if [[ ! "$answer" =~ ^[Nn]([Oo])?$ ]]; then
  dynavlan_stage || { fail 'Dynavlan stage failed.'; exit 1; }
 else DYNAVLAN_ACTIVATION='deferred-by-operator'; info 'Dynavlan deferred.'; fi
elif [[ "$VLANS" == true ]] || command -v dynavlan >/dev/null 2>&1; then
 dynavlan_stage || { fail 'Dynavlan stage failed.'; exit 1; }
else
 DYNAVLAN_ACTIVATION='deferred-in-yolo'; info 'YOLO: dynavlan installation deferred unless explicitly requested.'
fi
section 'REBOOT STATUS'
if [[ -f /var/run/reboot-required ]]; then
 REBOOT_REQUIRED=true
 warn 'Reboot required.'
 if [[ "$MODE" == interactive ]]; then read -r -p 'Reboot now? [y/N]: ' answer; [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]] && { sync; systemctl reboot; }; fi
else pass 'No reboot required.'; fi
section 'FINAL REPORT'
printf 'Network migration: %s\nDynavlan activation: %s\nVLAN maximum (default/selected): %s\n' "$NETWORK_STAGE" "$DYNAVLAN_ACTIVATION" "$VLAN_MAX_SELECTED"
printf 'Version: %s\nMode: %s\nUpdates before: %s\nUpdates remaining: %s\nExisting collector: %s\nInstalled this run: %s\nDomotz restarted: %s\nWebUI detected: %s\nWebUI address: %s\nReboot required: %s\nErrors: %s\nWarnings: %s\n' "$SCRIPT_VERSION" "$MODE" "$PENDING_BEFORE" "$PENDING_AFTER" "$EXISTING" "$INSTALLED" "$RESTARTED" "$( [[ -n "$WEBUI" ]] && echo true || echo false )" "${WEBUI:-not detected}" "$REBOOT_REQUIRED" "$ERRORS" "$WARNINGS"
if ((ERRORS)); then fail 'BETA PROVISIONING FAILED'; exit 1; fi
pass 'BETA PROVISIONING COMPLETED.'
[[ "$INSTALLED" == true && -n "$WEBUI" ]] && info "Complete first-time Domotz activation at $WEBUI"
exit 0
