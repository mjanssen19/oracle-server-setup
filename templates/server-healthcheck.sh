#!/bin/bash
# /usr/local/sbin/server-healthcheck [--quiet]   (root:root 0750, run monthly by server-healthcheck.timer)
# Read-only health report: disk, memory, failed units, patching, reboots, kernel errors, top journal
# errors, containers, time sync, Tailscale, SSH noise, cleanup/backup jobs. It changes nothing.
# Lines start with OK / WARN / INFO. The report is saved to /var/log/server-healthcheck/<date>.txt and,
# when there are warnings and /usr/local/sbin/notify.sh exists, a one-line summary is pushed.
# Thresholds can be overridden in /etc/server-healthcheck.conf. Review procedure: reference/health-check.md.
set -uo pipefail

DISK_WARN_PCT=80
MEM_WARN_PCT=90
DAYS=30                 # look-back window for journal and kernel checks
RESTART_WARN=20         # service restarts since boot before it counts as a crash loop
SSH_FAIL_WARN=1000      # failed SSH auths in DAYS before it is worth a look (is 22 open to the world?)
# shellcheck disable=SC1091
[ -r /etc/server-healthcheck.conf ] && . /etc/server-healthcheck.conf
QUIET=0; [ "${1:-}" = --quiet ] && QUIET=1
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 2; }

ok()   { echo "OK    $*"; }
warn() { echo "WARN  $*"; }
info() { echo "INFO  $*"; }
indent() { sed 's/^/        /'; }
has() { command -v "$1" >/dev/null; }

report() {
  echo "server-healthcheck $(hostname) $(date -u '+%F %T')Z — $(. /etc/os-release; echo "$PRETTY_NAME"), kernel $(uname -r), up $(uptime -p | sed 's/^up //')"
  echo

  echo "## Disk and memory"
  while read -r pct target; do
    p=${pct%\%}
    if [ "$p" -ge "$DISK_WARN_PCT" ]; then warn "disk $target at $pct"; else ok "disk $target at $pct"; fi
  done < <(df -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs --output=pcent,target | tail -n +2 | grep -v '^ *-')
  while read -r pct target; do
    p=${pct%\%}; [ "$p" -ge "$DISK_WARN_PCT" ] && warn "inodes $target at $pct"
  done < <(df -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs -x vfat --output=ipcent,target | tail -n +2 | grep -v '^ *-')
  read -r total avail < <(awk '/MemTotal/{t=$2}/MemAvailable/{a=$2}END{print t,a}' /proc/meminfo)
  used=$(( (total - avail) * 100 / total ))
  if [ "$used" -ge "$MEM_WARN_PCT" ]; then warn "memory ${used}% used"; else ok "memory ${used}% used ($(free -h | awk '/Mem:/{print $2}') total)"; fi
  swap=$(free | awk '/Swap:/{ if ($2>0) printf "%d", $3*100/$2; else print "none" }')
  if [ "$swap" = none ]; then warn "no swap"; elif [ "$swap" -ge 50 ]; then warn "swap ${swap}% used"; else ok "swap ${swap}% used"; fi
  info "load $(cut -d' ' -f1-3 /proc/loadavg) on $(nproc) CPUs"
  big=$(find /var/log -xdev -type f -size +500M -printf '%s %p\n' 2>/dev/null | sort -rn | awk '{printf "%.1fG %s\n",$1/2^30,$2}')
  [ -n "$big" ] && { warn "log files over 500 MB:"; indent <<<"$big"; }
  info "journal $(journalctl --disk-usage 2>/dev/null | grep -oE '[0-9.]+[KMGT]' | head -1)"
  echo

  echo "## Services"
  failed=$(systemctl list-units --failed --plain --no-legend 2>/dev/null | awk '{print $1}')
  if [ -n "$failed" ]; then warn "failed system units: $(echo $failed)"; else ok "no failed system units"; fi
  for u in $(ls /var/lib/systemd/linger 2>/dev/null); do
    uf=$(systemctl --user -M "$u@" list-units --failed --plain --no-legend 2>/dev/null | awk '{print $1}')
    [ -n "$uf" ] && warn "failed user units ($u): $(echo $uf)"
  done
  # Crash loops: a unit with Restart= never shows as failed, it just restarts forever.
  loops() {  # loops [systemctl args...]: services restarted more than RESTART_WARN times since boot
    "$@" list-units --type=service --all --plain --no-legend 2>/dev/null | awk '{print $1}' | grep '\.service$' \
      | xargs -r "$@" show -p Id -p NRestarts 2>/dev/null \
      | awk -F= -v max="$RESTART_WARN" '/^Id=/{id=$2} /^NRestarts=/{ if ($2>max) printf "%s(%s) ", id, $2 }'
  }
  l=$(loops systemctl); [ -n "$l" ] && warn "restart loops: $l"
  for u in $(ls /var/lib/systemd/linger 2>/dev/null); do
    l=$(loops systemctl --user -M "$u@"); [ -n "$l" ] && warn "restart loops ($u): $l"
  done
  for t in nightly-patch nightly-update server-cleanup restic-backup; do
    systemctl cat "$t.service" >/dev/null 2>&1 || continue
    res=$(systemctl show "$t.service" -p Result --value)
    last=$(systemctl show "$t.service" -p ExecMainExitTimestamp --value 2>/dev/null)
    if [ "$res" = success ]; then ok "$t last run: ${last:-unknown}"; else warn "$t result '$res' (last run ${last:-unknown})"; fi
  done
  echo

  echo "## Patching"
  if [ -f /var/run/reboot-required ]; then
    warn "reboot required since $(stat -c %y /var/run/reboot-required | cut -d. -f1) ($(sort -u /var/run/reboot-required.pkgs 2>/dev/null | head -5 | tr '\n' ' '))"
  else ok "no reboot pending"; fi
  up_days=$(( $(cut -d. -f1 /proc/uptime) / 86400 ))
  [ "$up_days" -gt 45 ] && warn "up $up_days days: is the running kernel the newest installed?"
  newest=$(ls /boot/vmlinuz-* 2>/dev/null | sed 's|/boot/vmlinuz-||' | sort -V | tail -1)
  [ -n "$newest" ] && [ "$newest" != "$(uname -r)" ] && warn "running $(uname -r), newest installed $newest"
  upg=$(apt list --upgradable 2>/dev/null | tail -n +2)
  held=$(apt-mark showhold 2>/dev/null)
  n=$(grep -c . <<<"$upg")
  if [ "$n" -gt 0 ]; then
    # Ubuntu phases some updates in over days; apt holds those back on purpose.
    phased=$(apt-get -s --with-new-pkgs upgrade 2>/dev/null | sed -n '/deferred due to phasing/,/^[^ ]/p' | grep '^ ' | xargs -n1)
    unheld=$(cut -d/ -f1 <<<"$upg" | grep -vxFf <(printf '%s\n' $held $phased ""))
    if [ -n "$unheld" ]; then warn "upgradable, not held or phased: $(echo $unheld | cut -c1-200)"; else ok "$n upgradable, all held or phased"; fi
    [ -n "$phased" ] && info "phased (apt waits on purpose): $(echo $phased)"
  else ok "no upgrades waiting"; fi
  [ -n "$held" ] && info "held: $(echo $held)"
  age=$(( ( $(date +%s) - $(stat -c %Y /var/lib/apt/lists 2>/dev/null || echo 0) ) / 86400 ))
  [ "$age" -gt 3 ] && warn "apt lists $age days old: is patching running?"
  has snap && { snap_lag=$(snap refresh --list 2>/dev/null | tail -n +2 | awk '{print $1}'); [ -n "$snap_lag" ] && info "snap refresh waiting: $(echo $snap_lag)"; }
  rc=$(dpkg -l | awk '/^rc/' | wc -l); [ "$rc" -gt 0 ] && info "$rc removed packages with config left (dpkg -l | grep ^rc)"
  echo

  echo "## Kernel and hardware (last $DAYS days)"
  k=$(journalctl -k -q --since "-${DAYS} days" --no-pager -o cat 2>/dev/null)
  oom=$(grep -ciE 'out of memory|oom-kill' <<<"$k"); [ "$oom" -gt 0 ] && warn "$oom OOM-killer messages: $(grep -oE 'Killed process [0-9]+ \([^)]*\)' <<<"$k" | sed 's/Killed process [0-9]* //' | sort | uniq -c | sort -rn | head -5 | xargs)"
  io=$(grep -v 'Kernel command line' <<<"$k" | grep -iE 'I/O error|EXT4-fs error|XFS .*error|blk_update_request|Buffer I/O|nvme[0-9]+.*(timeout|reset)|ata[0-9.]+: (failed|exception)' | sort | uniq -c | sort -rn | head -5)
  [ -n "$io" ] && { warn "disk/IO errors:"; indent <<<"$io"; }
  seg=$(grep -c 'segfault' <<<"$k"); [ "$seg" -gt 0 ] && warn "$seg segfaults: $(grep -oE '[^ ]+\[[0-9]+\]: segfault' <<<"$k" | sed -E 's/\[[0-9]+\].*//' | sort | uniq -c | sort -rn | head -5 | xargs)"
  [ "$oom$seg" = 00 ] && [ -z "$io" ] && ok "no OOM kills, IO errors or segfaults"
  if has smartctl; then
    for d in $(lsblk -dno NAME,TYPE | awk '$2=="disk"{print $1}'); do
      h=$(smartctl -H "/dev/$d" 2>/dev/null | grep -iE 'overall-health|SMART Health Status' | awk -F: '{print $2}' | xargs)
      [ -n "$h" ] && { case $h in PASSED|OK) ok "SMART $d $h" ;; *) warn "SMART $d $h" ;; esac; }
    done
  fi
  echo

  echo "## Top journal errors (priority err and worse, last 7 days, digits folded)"
  top=$(journalctl -p 3 -q --since "-7 days" --no-pager -o short-iso 2>/dev/null | cut -d' ' -f3- \
        | sed -E 's/\[[0-9]+\]//; s/[0-9a-f]{12,}/<id>/g; s/[0-9]+/N/g' | cut -c1-170 | sort | uniq -c | sort -rn | head -12)
  if [ -n "$top" ]; then info "most frequent:"; indent <<<"$top"; else ok "no err-level journal messages"; fi
  echo
  echo "## Noisiest log sources (last 24 hours, any priority)"
  noisy=$(journalctl -q --since "-1 day" --no-pager -o short-iso 2>/dev/null | awk '{print $3}' | sed -E 's/\[[0-9]+\]//; s/:$//' \
          | sort | uniq -c | sort -rn | head -6)
  n1=$(head -1 <<<"$noisy" | awk '{print $1}')
  if [ "${n1:-0}" -gt 20000 ]; then
    warn "$(head -1 <<<"$noisy" | awk '{print $2}') logged $n1 lines in 24h; most common:"
    journalctl -q --since "-1 day" --no-pager -o cat -t "$(head -1 <<<"$noisy" | awk '{print $2}')" 2>/dev/null \
      | sed -E 's/[0-9]+/N/g' | cut -c1-170 | sort | uniq -c | sort -rn | head -3 | indent
  fi
  indent <<<"$noisy"
  echo

  echo "## Containers"
  if has docker && docker info >/dev/null 2>&1; then
    bad=$(docker ps -a --format '{{.Names}} {{.Status}}' | grep -vE ' Up ' | grep -vE 'Exited \(0\)')
    unh=$(docker ps --format '{{.Names}} {{.Status}}' | grep -E 'unhealthy|Restarting')
    [ -n "$bad" ] && { warn "docker containers not running:"; indent <<<"$bad"; }
    [ -n "$unh" ] && { warn "docker containers unhealthy/restarting:"; indent <<<"$unh"; }
    rs=$(docker inspect --format '{{.Name}} {{.RestartCount}}' $(docker ps -q) 2>/dev/null | awk '$2>5{print}')
    [ -n "$rs" ] && { warn "containers with >5 restarts:"; indent <<<"$rs"; }
    [ -z "$bad$unh$rs" ] && ok "docker: $(docker ps -q | wc -l) running, none unhealthy"
    [ -f /etc/docker/daemon.json ] && grep -q max-size /etc/docker/daemon.json || info "docker has no log size limit (daemon.json log-opts)"
  fi
  for u in $(ls /var/lib/systemd/linger 2>/dev/null); do
    uid=$(id -u "$u"); has podman || continue
    out=$(cd / && setpriv --reuid="$u" --regid="$(id -g "$u")" --init-groups -- env HOME="$(getent passwd "$u" | cut -d: -f6)" XDG_RUNTIME_DIR=/run/user/$uid \
          podman ps -a --format '{{.Names}} {{.Status}}' 2>/dev/null) || continue
    [ -z "$out" ] && continue
    bad=$(grep -vE ' Up ' <<<"$out" | grep -vE 'Exited \(0\)')
    if [ -n "$bad" ]; then warn "podman ($u) not running:"; indent <<<"$bad"; else ok "podman ($u): $(grep -c . <<<"$out") running"; fi
  done
  echo

  echo "## Network and access"
  if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = yes ]; then ok "clock NTP-synchronised"; else warn "clock not NTP-synchronised"; fi
  if has tailscale; then
    st=$(tailscale status --self --peers=false --json 2>/dev/null | grep -oE '"Online": *(true|false)' | head -1 | grep -o 'true\|false')
    if [ "$st" = true ]; then ok "tailscale online"; else warn "tailscale not online"; fi
    tailscale version --upstream 2>/dev/null | grep -q 'upstream' && \
      { cur=$(tailscale version | head -1); up=$(tailscale version --upstream 2>/dev/null | awk '/upstream/{print $2}'); [ -n "$up" ] && [ "$cur" != "$up" ] && info "tailscale $cur, upstream $up"; }
  fi
  systemctl list-units --type=service --state=running --plain --no-legend 2>/dev/null | grep -q cloudflared && ok "cloudflared running"
  sshfail=$(journalctl -q --since "-${DAYS} days" -u ssh -u sshd --no-pager -o cat 2>/dev/null | grep -cE 'Failed password|Invalid user|authentication failure')
  if [ "$sshfail" -gt "$SSH_FAIL_WARN" ]; then warn "$sshfail failed SSH auths in $DAYS days (is 22 open to the world?)"; else ok "$sshfail failed SSH auths in $DAYS days"; fi
  has fail2ban-client && info "fail2ban: $(fail2ban-client status sshd 2>/dev/null | grep -E 'Currently banned|Total banned' | xargs)"
  pub=$(ss -Hltn 2>/dev/null | awk '{print $4}' | grep -vE '^(127\.|\[::1\]|\[?fe80|100\.|\[fd7a)' | sed -E 's/.*:([0-9]+)$/\1/' | sort -un | xargs)
  info "TCP listening on non-loopback/non-tailnet addresses, ports: ${pub:-none}"
  if has snap && snap list oracle-cloud-agent >/dev/null 2>&1; then info "oracle-cloud-agent $(snap list oracle-cloud-agent | awk 'NR==2{print $2}')"; fi
}

out=$(report)
# report runs in a subshell, so count warnings from its text.
nwarn=$(grep -c '^WARN' <<<"$out")
mkdir -p /var/log/server-healthcheck && chmod 750 /var/log/server-healthcheck
file=/var/log/server-healthcheck/$(date -u +%F).txt
printf '%s\n' "$out" > "$file"
find /var/log/server-healthcheck -name '*.txt' -mtime +400 -delete
[ "$QUIET" = 1 ] || printf '%s\n\n' "$out"
echo "== $nwarn warning(s); report saved to $file"
if [ "$nwarn" -gt 0 ] && [ -x /usr/local/sbin/notify.sh ] && [ -n "${INVOCATION_ID:-}" ]; then
  /usr/local/sbin/notify.sh "Monthly health check: $nwarn warning(s): $(grep '^WARN' <<<"$out" | cut -c7- | cut -c1-60 | head -5 | paste -sd ';' -)"
fi
exit 0
