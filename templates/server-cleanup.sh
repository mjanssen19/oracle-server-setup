#!/bin/bash
# /usr/local/sbin/server-cleanup [--dry-run]   (root:root 0750, run by server-cleanup.timer)
# Frees disk space by removing things that are re-downloaded or rebuilt on demand:
#   - old versions of remote dev tools: VS Code / Cursor / Windsurf server builds, Codex, Claude Code, Warp
#   - package caches: npm (_cacache, unused _npx), pip, node-gyp, go-build, yarn, bun, uv/pnpm (their own prune)
#   - old Playwright browser revisions nobody has opened in PLAYWRIGHT_UNUSED_DAYS
#   - apt package cache, crash dumps older than 30 days
#   - Docker / rootless Docker / Podman: dangling images, old build cache, oversized container logs;
#     unused tagged images and anonymous volumes only for the owners listed in the config
# Never touched: app data, git checkouts, named volumes, running containers, the newest version of a tool,
# a version a running process uses, a version a symlink in a bin dir points to, anything changed in KEEP_DAYS.
# Config (optional): /etc/server-cleanup.conf. Host-specific extras: executables in /etc/server-cleanup.d/,
# run as root with DRY_RUN=0|1 in the environment. Failures are pushed with /usr/local/sbin/notify.sh if present.
set -uo pipefail

KEEP_DAYS=3                     # tool versions changed more recently than this are kept
PLAYWRIGHT_UNUSED_DAYS=30       # old browser revisions are removed once unopened this long
DOCKER_LOG_MAX_MB=500           # container json logs bigger than this are truncated
PRUNE_UNUSED_IMAGES_USERS=""    # image owners ("root" = system Docker/Podman) whose unused tagged images go too;
                                # "owner:docker" or "owner:podman" limits it to that engine
PRUNE_VOLUMES_USERS=""          # owners whose unused anonymous volumes go (Docker >= 23 keeps named volumes)
SKIP_USERS=""                   # users whose home is left alone
# shellcheck disable=SC1091
[ -r /etc/server-cleanup.conf ] && . /etc/server-cleanup.conf

DRY_RUN=0
case "${1:-}" in
  --dry-run|-n) DRY_RUN=1 ;;
  "") ;;
  *) echo "usage: $0 [--dry-run]" >&2; exit 2 ;;
esac
export DRY_RUN
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 2; }
exec 9>/run/server-cleanup.lock
flock -n 9 || { echo "already running"; exit 0; }

FAILED=()
FREED_KB=0
USED=$(mktemp)
trap 'rm -f "$USED"' EXIT

log()  { echo "$*"; }
fail() { echo "FAILED: $*"; FAILED+=("$*"); }
human() { numfmt --to=iec --suffix=B $(( $1 * 1024 )); }
listed() { case " $2 " in *" $1 "*) return 0 ;; esac; return 1; }
# as_user USER CMD...: drop to USER without a PAM session (runuser logs two journal lines per call).
as_user() {
  local u=$1; shift
  [ "$u" = root ] && { "$@"; return; }
  setpriv --reuid="$u" --regid="$(id -g "$u")" --init-groups -- \
    env HOME="$(getent passwd "$u" | cut -d: -f6)" USER="$u" LOGNAME="$u" "$@"
}

# Paths running processes use: executables, working dirs, command-line arguments.
snapshot_used() {
  local p
  for p in /proc/[0-9]*; do
    readlink "$p/exe" 2>/dev/null
    readlink "$p/cwd" 2>/dev/null
    { tr '\0' '\n' < "$p/cmdline"; } 2>/dev/null; echo
  done | grep '^/' | sort -u > "$USED"
}
in_use() { grep -qxF -- "$1" "$USED" || grep -qF -- "$1/" "$USED"; }

# remove OWNER PATH REASON: delete as the owner, so a root process never follows a user's symlinks.
remove() {
  local owner=$1 path=$2 why=$3 kb
  [ -e "$path" ] && [ ! -L "$path" ] || return 0
  kb=$(du -sk "$path" 2>/dev/null | cut -f1); kb=${kb:-0}
  if [ "$DRY_RUN" = 1 ]; then
    log "  would remove $path ($(human "$kb"), $why)"
  elif as_user "$owner" rm -rf --one-file-system -- "$path"; then
    log "  removed $path ($(human "$kb"), $why)"
  else
    fail "rm $path"; return 0
  fi
  FREED_KB=$(( FREED_KB + kb ))
}

# Files that symlinks in the usual bin dirs (or next to the versions) resolve to: the active versions.
link_targets() {
  local home=$1 parent=$2 l
  for l in "$home"/.local/bin/* "$home"/bin/* "$home"/.npm-global/bin/* /usr/local/bin/* \
           "$parent"/* "$(dirname "$parent")"/*; do
    [ -L "$l" ] && readlink -f "$l"
  done 2>/dev/null
}

# prune_versions OWNER HOME PARENT GLOB: keep the newest (by mtime and by version number), the linked,
# the in-use and the recently changed entries matching GLOB in PARENT; remove the rest.
prune_versions() {
  local owner=$1 home=$2 parent=$3 glob=$4 newest_t newest_v targets e
  [ -d "$parent" ] || return 0
  mapfile -t entries < <(find "$parent" -mindepth 1 -maxdepth 1 -name "$glob" ! -type l)
  [ "${#entries[@]}" -gt 1 ] || return 0
  newest_t=$(ls -dt -- "${entries[@]}" | head -1)
  newest_v=$(printf '%s\n' "${entries[@]}" | sort -V | tail -1)
  targets=$(link_targets "$home" "$parent")
  for e in "${entries[@]}"; do
    [ "$e" = "$newest_t" ] || [ "$e" = "$newest_v" ] && continue
    grep -qxF -- "$e" <<<"$targets" && continue
    grep -qF -- "$e/" <<<"$targets" && continue
    in_use "$e" && { log "  keep $e (in use)"; continue; }
    [ -n "$(find "$e" -maxdepth 0 -mtime -"$KEEP_DAYS")" ] && continue
    remove "$owner" "$e" "old version"
  done
}

user_bin() {  # user_bin HOME NAME: find a user-installed tool without relying on their shell profile
  local c
  for c in "$1/.local/bin/$2" "$1/.cargo/bin/$2" "$1/.npm-global/bin/$2" "$1/.local/share/pnpm/$2" \
           /usr/local/bin/"$2" /usr/bin/"$2" /snap/bin/"$2"; do
    [ -x "$c" ] && { echo "$c"; return 0; }
  done
  return 1
}

clean_home() {
  local u=$1 h=$2 d srv e bin group
  log "== $u ($h)"
  # Remote editor servers: the client reinstalls a missing build on the next connect.
  for srv in .vscode-server .vscode-server-insiders .cursor-server .windsurf-server; do
    prune_versions "$u" "$h" "$h/$srv/cli/servers" 'Stable-*'
    prune_versions "$u" "$h" "$h/$srv/cli/servers" 'Insiders-*'
    prune_versions "$u" "$h" "$h/$srv" 'code-*'
  done
  prune_versions "$u" "$h" "$h/.codex/packages/standalone/releases" '*'
  prune_versions "$u" "$h" "$h/.local/share/claude/versions" '*'
  prune_versions "$u" "$h" "$h/.warp/remote-server" 'oz-v*'

  # Plain download caches.
  for d in .npm/_cacache .cache/pip .cache/node-gyp .cache/go-build .cache/yarn .bun/install/cache; do
    [ -d "$h/$d" ] && remove "$u" "$h/$d" cache
  done
  # npx installs: MCP servers often run from here, so only remove entries no process uses.
  if [ -d "$h/.npm/_npx" ]; then
    for e in "$h"/.npm/_npx/*; do
      [ -d "$e" ] || continue
      in_use "$e" && continue
      remove "$u" "$e" "npx cache"
    done
  fi
  # uv and pnpm hard-link into environments, so use their own prune (drops only unreferenced entries).
  if [ -d "$h/.cache/uv" ] && bin=$(user_bin "$h" uv); then
    if [ "$DRY_RUN" = 1 ]; then log "  would run: uv cache prune ($(du -sh "$h/.cache/uv" | cut -f1) cache)"
    else as_user "$u" env HOME="$h" "$bin" cache prune -q || fail "$u: uv cache prune"; fi
  fi
  if [ -d "$h/.local/share/pnpm/store" ] && bin=$(user_bin "$h" pnpm); then
    if [ "$DRY_RUN" = 1 ]; then log "  would run: pnpm store prune ($(du -sh "$h/.local/share/pnpm/store" | cut -f1) store)"
    else (cd "$h" && as_user "$u" env HOME="$h" "$bin" store prune >/dev/null) || fail "$u: pnpm store prune"; fi
  fi

  # Playwright: per browser keep the newest revision; older ones go once unopened for a while.
  if [ -d "$h/.cache/ms-playwright" ]; then
    if findmnt -no OPTIONS -T "$h" | grep -qw noatime; then
      log "  skip ms-playwright (noatime mount, cannot tell what is used)"
    else
      for group in $(find "$h/.cache/ms-playwright" -mindepth 1 -maxdepth 1 -type d -name '*-[0-9]*' \
                       -printf '%f\n' | sed 's/-[0-9]*$//' | sort -u); do
        mapfile -t revs < <(find "$h/.cache/ms-playwright" -mindepth 1 -maxdepth 1 -type d \
                              -regex ".*/${group}-[0-9]+" | sort -V)
        for e in "${revs[@]:0:${#revs[@]}-1}"; do
          [ -n "$(find "$e" -type f -atime -"$PLAYWRIGHT_UNUSED_DAYS" -print -quit)" ] && continue
          in_use "$e" && continue
          remove "$u" "$e" "old Playwright revision, unopened ${PLAYWRIGHT_UNUSED_DAYS}d"
        done
      done
    fi
  fi
}

# container_prune OWNER TOOL [ENV...]: TOOL is docker or podman, ENV points it at a rootless instance.
container_prune() {
  local owner=$1 tool=$2; shift 2
  local run=(env "$@" "$tool")
  [ "$owner" != root ] && run=(as_user "$owner" env "$@" "$tool")
  (cd / && "${run[@]}" info >/dev/null 2>&1) || { log "  $tool for $owner not reachable, skipped"; return 0; }
  log "== $tool ($owner)"
  local unused=0 vols=0
  { listed "$owner" "$PRUNE_UNUSED_IMAGES_USERS" || listed "$owner:$tool" "$PRUNE_UNUSED_IMAGES_USERS"; } && unused=1
  listed "$owner" "$PRUNE_VOLUMES_USERS" && vols=1
  if [ "$DRY_RUN" = 1 ]; then
    (cd / && "${run[@]}" system df) | sed 's/^/  /'
    log "  would prune: dangling images$( [ "$tool" = docker ] && echo ', build cache >7d')$( [ $unused = 1 ] && echo ', unused images >7d')$( [ $vols = 1 ] && echo ', unused anonymous volumes')"
    return 0
  fi
  (cd / && "${run[@]}" image prune -f --filter until=24h >/dev/null) || fail "$owner: $tool image prune"
  [ "$tool" = docker ] && { (cd / && "${run[@]}" builder prune -f --filter until=168h >/dev/null) || fail "$owner: docker builder prune"; }
  [ $unused = 1 ] && { (cd / && "${run[@]}" image prune -af --filter until=168h >/dev/null) || fail "$owner: $tool image prune -a"; }
  [ $vols = 1 ] && { (cd / && "${run[@]}" volume prune -f >/dev/null) || fail "$owner: $tool volume prune"; }
  log "  pruned"
}

before=$(df -k --output=used / | tail -1)
log "server-cleanup $(date -u '+%F %T')Z on $(hostname)$( [ "$DRY_RUN" = 1 ] && echo ' (dry run)')"
snapshot_used

# Homes: root plus regular users.
while IFS=: read -r u _ uid _ _ h _; do
  { [ "$uid" = 0 ] || { [ "$uid" -ge 1000 ] && [ "$uid" -lt 60000 ]; }; } || continue
  [ -d "$h" ] && [ "$h" != / ] || continue
  listed "$u" "$SKIP_USERS" && continue
  clean_home "$u" "$h"
done < <(getent passwd)

log "== system"
kb=$(du -sk /var/cache/apt/archives 2>/dev/null | cut -f1)
if [ "$DRY_RUN" = 1 ]; then log "  would run: apt-get clean ($(human "${kb:-0}"))"
elif apt-get -o DPkg::Lock::Timeout=120 clean; then FREED_KB=$(( FREED_KB + ${kb:-0} ))
else fail "apt-get clean"; fi
while read -r f; do remove root "$f" "crash dump >30d"; done \
  < <(find /var/crash -maxdepth 1 -type f -mtime +30 2>/dev/null)

# Container engines: system Docker, then per user rootless Docker and Podman, then system Podman.
if command -v docker >/dev/null; then
  container_prune root docker
  while read -r f; do
    kb=$(du -k "$f" | cut -f1)
    if [ "$DRY_RUN" = 1 ]; then log "  would truncate $f ($(human "$kb"))"
    else truncate -s 0 "$f" && log "  truncated $f ($(human "$kb"))" && FREED_KB=$(( FREED_KB + kb )); fi
  done < <(find /var/lib/docker/containers -name '*-json.log' -size +"${DOCKER_LOG_MAX_MB}"M 2>/dev/null)
fi
while IFS=: read -r u _ uid _ _ h _; do
  [ "$uid" -ge 1000 ] && [ "$uid" -lt 60000 ] || continue
  listed "$u" "$SKIP_USERS" && continue
  rt=/run/user/$uid
  [ -S "$rt/docker.sock" ] && container_prune "$u" docker XDG_RUNTIME_DIR="$rt" DOCKER_HOST="unix://$rt/docker.sock"
  if command -v podman >/dev/null && [ -d "$h/.local/share/containers/storage" ]; then
    if [ -d "$rt" ]; then container_prune "$u" podman XDG_RUNTIME_DIR="$rt" HOME="$h"
    else log "  podman for $u skipped (no $rt; enable lingering)"; fi
  fi
done < <(getent passwd)
command -v podman >/dev/null && [ -d /var/lib/containers/storage ] && container_prune root podman

# Host-specific extras.
for hook in /etc/server-cleanup.d/*; do
  [ -f "$hook" ] && [ -x "$hook" ] || continue
  log "== hook $(basename "$hook")"
  "$hook" || fail "hook $(basename "$hook")"
done

after=$(df -k --output=used / | tail -1)
if [ "$DRY_RUN" = 1 ]; then
  log "== would free about $(human "$FREED_KB") from files (container prunes come on top)"
else
  log "== freed $(human $(( before > after ? before - after : 0 ))) on /; $(df -h --output=used,size,pcent / | tail -1)"
fi
if [ "${#FAILED[@]}" -gt 0 ]; then
  [ "$DRY_RUN" = 0 ] && [ -x /usr/local/sbin/notify.sh ] && \
    /usr/local/sbin/notify.sh "server-cleanup: ${#FAILED[@]} step(s) failed: ${FAILED[*]}"
  exit 1
fi
