#!/usr/bin/env bash
# Installed as /usr/local/bin/sportdb-react-receive-release. It is the only command the
# deploy SSH key can run: reads a release tarball on stdin, activates it, and
# rolls back if the new release doesn't respond.
set -euo pipefail
umask 022

ROOT=/srv/sportdb-react
KEEP=3

exec 9>"$ROOT/.lock"
flock -n 9 || { echo "Another deploy is in progress" >&2; exit 1; }

release="$ROOT/releases/$(date -u +%Y%m%d%H%M%S)"
previous="$(readlink "$ROOT/current" || true)"

activate() {
  ln -sfn "$1" "$ROOT/current.new"
  mv -T "$ROOT/current.new" "$ROOT/current"
  sudo -n /usr/bin/systemctl restart sportdb-react.service
}

healthy() {
  for _ in $(seq 1 20); do
    sleep 1
    curl -fsS -o /dev/null --max-time 5 http://127.0.0.1:3000/ 2>/dev/null && return 0
  done
  return 1
}

mkdir "$release"
if ! tar -xzf - --no-same-owner -C "$release" || [ ! -f "$release/server.js" ]; then
  rm -rf "$release"
  echo "Invalid release archive; nothing was changed" >&2
  exit 1
fi

if ! activate "$release" || ! healthy; then
  echo "New release failed its health check" >&2
  if [ -n "$previous" ] && [ -d "$previous" ]; then
    if activate "$previous" && healthy; then
      echo "Rolled back to $(basename "$previous")" >&2
    else
      echo "Rolled back to $(basename "$previous"), but it isn't responding either" >&2
    fi
    rm -rf "$release"
  else
    echo "No previous release to roll back to. On the droplet, run: journalctl -u sportdb-react" >&2
  fi
  exit 1
fi

echo "Deployed $(basename "$release")"

# Release names are timestamps, so a reverse name sort is newest first.
find "$ROOT/releases" -mindepth 1 -maxdepth 1 -type d | sort -r | tail -n +$((KEEP + 1)) | xargs -r rm -rf
