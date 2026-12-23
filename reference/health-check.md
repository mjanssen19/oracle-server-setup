# Monthly health check

Two parts. A script on each server collects the facts. Then an agent (or you) reads the reports, checks
what a script can't judge, and writes the result in the server's setup log. Takes 15–30 minutes for a few
servers.

## 1. The report (automatic)

[`templates/server-healthcheck.sh`](../templates/server-healthcheck.sh), installed as
`/usr/local/sbin/server-healthcheck`, runs from `server-healthcheck.timer` on the first Monday of the
month at 08:00 UTC. It is **read-only**. It saves `/var/log/server-healthcheck/<date>.txt` (kept for
about 13 months) and pushes a one-line summary through `notify.sh` when there are warnings.

```bash
sudo install -m 750 -o root -g root templates/server-healthcheck.sh /usr/local/sbin/server-healthcheck
sudo install -m 644 templates/server-healthcheck.service templates/server-healthcheck.timer /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now server-healthcheck.timer
sudo server-healthcheck                      # run it now, prints the report
```

Lines start with `OK`, `WARN` or `INFO`. It checks:

| Section | Warns on |
|---|---|
| Disk and memory | a filesystem or its inodes ≥ 80%, memory ≥ 90%, no swap or swap ≥ 50%, log files over 500 MB |
| Services | failed units (system, and user units of lingering users), **restart loops** (> 20 restarts since boot: `Restart=` hides a crash loop from `--failed`), last result of nightly-patch / nightly-update / server-cleanup / restic-backup |
| Patching | reboot pending, running kernel older than the newest installed, up > 45 days, upgrades waiting that are neither held nor phased, apt lists older than 3 days |
| Kernel (30 days) | OOM kills, disk/IO errors, segfaults, SMART status if `smartctl` exists |
| Journal | lists the most frequent err-level messages (7 days); warns when one source logged > 20,000 lines in 24 h, with its top messages |
| Containers | Docker/Podman containers exited non-zero, unhealthy, restarting, > 5 restarts; notes a missing Docker log size limit |
| Network | clock not NTP-synced, Tailscale offline, > 1000 failed SSH logins in 30 days; lists TCP ports bound to non-loopback, non-tailnet addresses |

Thresholds can be changed in `/etc/server-healthcheck.conf` (`DISK_WARN_PCT`, `MEM_WARN_PCT`, `DAYS`,
`RESTART_WARN`, `SSH_FAIL_WARN`).

## 2. The review (agent or human, monthly)

Collect the reports from every server, from wherever the agent runs:

```bash
for h in server1 server2; do echo "#### $h"; ssh "$h" 'sudo server-healthcheck --quiet; sudo cat "$(ls -t /var/log/server-healthcheck/*.txt | head -1)"'; done
```

Then for each server:

1. **Every WARN gets an outcome:** fixed, accepted (write down why, and raise the threshold or the
   config so it stops warning), or a task with a date. Don't let a known warning repeat month after month.
2. **Read the "most frequent" and "noisiest" lists**, even without warnings. A source that suddenly logs
   10× more is usually a loop.
3. **Things the script can't see**, check by hand:
   - Oracle boot volume backups exist and are recent (Console or `oci bv boot-volume-backup list`).
   - restic: `restic snapshots --latest 1` is recent; do a test restore every quarter.
   - Healthchecks.io / ntfy: the last ping arrived; send one test push.
   - Cloudflare: tunnel healthy, hostnames still wanted, Access policies still right.
   - Tailscale admin console: devices, key expiry, ACL/SSH policy still minimal.
   - `~/.ssh/authorized_keys` and `/etc/sudoers.d/` for every user: every key and rule still has an owner.
   - Disk trend: compare used space with last month's report. Growth the cleanup doesn't remove needs
     an owner (app data, agent job dirs, models).
   - Ports listed under "TCP listening on non-loopback": each one is meant to be there, and the cloud
     firewall (Oracle Security List, home router) blocks the ones that shouldn't be public.
4. **Write the result** in the server's setup log: date, warnings and their outcomes, disk used.
