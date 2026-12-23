# Disk cleanup: what fills a dev/agent server, and the twice-weekly cleanup

A server you use with VS Code Remote-SSH, Warp, Claude Code, Codex, npm and containers fills up
without anything going wrong. On the reference servers in October 2026 this was 4–12 GB per box,
and up to 50 GB on one, almost all of it re-downloadable:

| What | Where | Why it grows | Seen |
|---|---|---|---|
| VS Code / Cursor / Windsurf server builds | `~/.vscode-server/cli/servers/Stable-*`, `~/.vscode-server/code-*` | one ~600 MB build per client update, never removed | 4–6 builds, 2.5–3.2 GB |
| Warp remote server | `~/.warp/remote-server/oz-v*` | one ~200 MB binary per weekly release | 27 versions, 5.3 GB |
| Claude Code | `~/.local/share/claude/versions/*` | ~245 MB per version | 3–4 versions |
| Codex | `~/.codex/packages/standalone/releases/*` | ~390 MB per release | 2–3 releases |
| npm | `~/.npm/_cacache`, `~/.npm/_npx` | download cache plus every `npx` package | 1–3 GB |
| pip, uv, pnpm, node-gyp, go-build, bun, yarn | `~/.cache/...`, `~/.local/share/pnpm/store` | caches | up to 2 GB each |
| Playwright browsers | `~/.cache/ms-playwright/<browser>-<rev>` | one per Playwright version a project used | 2.6 GB |
| apt | `/var/cache/apt/archives` | `.deb` files from patching | 0.2–0.7 GB |
| Docker / Podman | dangling images, build cache, anonymous volumes | updates leave old layers; CI service containers leave one anonymous volume per job | 18 GB of CI volumes on one box |
| Container logs | `/var/lib/docker/containers/*/*-json.log` | default `json-file` driver has no size limit | 0.7 GB from one exporter |

## The script

[`templates/server-cleanup.sh`](../templates/server-cleanup.sh), installed as
`/usr/local/sbin/server-cleanup`, runs twice a week from a systemd timer. It goes through root and
every regular user's home, then the container engines, then host-specific hooks.

**Removes:**
- Old versions of the remote tools above. The client or the tool's updater installs a missing
  version again (VS Code re-downloads its server on the next connect, about a minute).
- The plain caches (`_cacache`, pip, node-gyp, go-build, yarn, bun).
- `_npx` entries no process is using. MCP servers often run from there.
- uv and pnpm through their own `cache prune` / `store prune`, because they hard-link into environments.
- Playwright revisions older than the newest of each browser, once unopened for 30 days (atime-based,
  skipped on `noatime` mounts).
- `apt-get clean`, crash dumps older than 30 days, container json logs over 500 MB (truncated).
- Docker / rootless Docker / Podman: dangling images and build cache older than 7 days. Unused tagged
  images and anonymous volumes only for owners listed in the config (a CI runner user, typically).

**Never touches:** app data, git checkouts, named volumes, running containers, the newest version
of a tool (by date and by version number), a version a symlink in `~/.local/bin`, `~/.npm-global/bin` or
`/usr/local/bin` points to, a version any running process uses (exe, cwd or argument), or anything
changed in the last 3 days. Deletes run as the file's owner, so root never follows a user's symlink.

**Doesn't do, on purpose (decide per server):**
- Journal size: set `SystemMaxUse=` in a journald drop-in (`templates/journald-99-persistent.conf`)
  instead of vacuuming. A home server without a cap reached 2.2 GB.
- Docker log rotation: set it in `/etc/docker/daemon.json`
  (`{"log-driver":"json-file","log-opts":{"max-size":"50m","max-file":"3"}}`). It applies to containers
  created afterwards, so recreate them (`docker compose up -d --force-recreate`). Until then the script
  truncates logs over 500 MB.
- Old snap revisions: `snap set system refresh.retain=2` if you want fewer than the default 3.
- Unused tagged images on a home server: an image for a stack you stopped is still wanted. Look at
  `docker images` and remove by hand.
- App data that is merely big: agent profiles, Claude Code `~/.claude/jobs` and `projects`, `.next`
  build dirs, Hugging Face models. Ask the owner.

## Install

```bash
sudo install -m 750 -o root -g root templates/server-cleanup.sh /usr/local/sbin/server-cleanup
sudo install -m 644 templates/server-cleanup.service templates/server-cleanup.timer /etc/systemd/system/
sudo install -m 644 templates/server-cleanup.conf /etc/server-cleanup.conf    # optional; edit the owner lists
sudo install -d -m 750 /etc/server-cleanup.d                                   # optional host hooks
sudo /usr/local/sbin/server-cleanup --dry-run      # read the list before the first real run
sudo systemctl daemon-reload && sudo systemctl enable --now server-cleanup.timer
sudo systemctl start server-cleanup.service && journalctl -u server-cleanup -o cat -n 40
```

The timer runs Monday and Thursday at 02:15 UTC (+ up to 15 min), before a 03:00–04:00 patch window,
so `apt-get clean` never waits on the apt lock. Failed steps are pushed through
`/usr/local/sbin/notify.sh` when it exists (see backups-and-monitoring.md); otherwise check
`systemctl status server-cleanup`.

Rootless Podman/Docker for a service user is only reached when that user has a runtime dir
(`loginctl enable-linger <user>`), which a rootless runner needs anyway.

## Hooks

Executables in `/etc/server-cleanup.d/` run as root after the built-in steps, with `DRY_RUN=0|1` in the
environment. They must honour `DRY_RUN`. Example: alfred's `50-openclaw-runtimes` removes OpenClaw's
retained updater runtimes (~590 MB per update), which OpenClaw itself only cleans on the next update.
