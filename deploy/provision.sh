#!/usr/bin/env bash
# Adds this site to the droplet it shares with sportdb-mysql:
#   sudo ./provision.sh <domain> "<deploy public key>"
#
# Only adds things named sportdb-react, plus Node. The one change to sportdb-mysql's
# files is letting nginx pass through four folders to reach its images. Server-wide setup (firewall,
# SSH, nginx, certbot, updates) belongs to sportdb-mysql's deploy/README.md and is
# left alone. Every conflict check runs before anything is changed.
# Safe to re-run. See README.md for the full first-deploy steps.
set -euo pipefail

APP=sportdb-react           # runs the site, can't log in
DEPLOY_USER=$APP-deploy     # uploads releases, can't read the site's secrets
RECEIVE=/usr/local/bin/$APP-receive-release
IMAGES=/srv/sportdb/shared/site/public
PORT=3000
NODE_MAJOR=24

die() { echo "ERROR: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "run with sudo"
[ $# -eq 2 ] || die "usage: $0 <domain> \"<deploy public key>\""

DOMAIN=$1
DEPLOY_KEY=$2
HERE="$(cd "$(dirname "$0")" && pwd)"

echo "==> Checking for conflicts"
[[ "$DOMAIN" =~ ^[a-z0-9.-]+$ ]] || die "invalid domain: $DOMAIN"
[[ "$DEPLOY_KEY" != *$'\n'* ]] && ssh-keygen -lf - <<<"$DEPLOY_KEY" >/dev/null \
  || die "second argument is not a valid SSH public key"

systemctl is-active --quiet nginx || die "nginx isn't running; set up the server first (see README.md)"
nginx -t 2>/dev/null || die "the current nginx config is already broken; run nginx -t"

# Another site already answering for this domain?
taken="$(nginx -T 2>/dev/null | awk -v d="$DOMAIN" -v own="/$APP" '
  /^# configuration file / { file = $4; names = 0; next }
  /^[ \t]*#/ { next }
  index(file, own ":") == 0 && index(file, own "-assets:") == 0 {
    gsub(/[;{}]/, " & ")
    for (i = 1; i <= NF; i++) {
      if ($i == "server_name") names = 1
      else if ($i == ";") names = 0
      else if (names && ($i == d || $i == "www." d || $i == "assets." d)) print substr(file, 1, length(file) - 1)
    }
  }' | sort -u)"
[ -z "$taken" ] || die "$DOMAIN, or its www. or assets. address, is already served by: $taken"

[ -d "$IMAGES" ] || die "$IMAGES doesn't exist; set up sportdb-mysql first"

if ! systemctl is-active --quiet "$APP" && [ -n "$(ss -Hltn "sport = :$PORT")" ]; then
  die "port $PORT is already in use by another program"
fi

if command -v node >/dev/null; then
  [[ "$(node --version)" == v$NODE_MAJOR.* ]] \
    || die "Node $(node --version) is installed. Check nothing else needs it before moving to $NODE_MAJOR"
fi

export DEBIAN_FRONTEND=noninteractive
# Stop apt from restarting other services (the API, the database) as a side effect.
export NEEDRESTART_SUSPEND=1

if [ ! -x /usr/bin/node ]; then
  echo "==> Node $NODE_MAJOR"
  # From NodeSource, so security releases arrive through apt.
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource.gpg.key -o /usr/share/keyrings/nodesource.asc
  echo "deb [signed-by=/usr/share/keyrings/nodesource.asc] https://deb.nodesource.com/node_$NODE_MAJOR.x nodistro main" \
    > /etc/apt/sources.list.d/nodesource.list
  apt-get update -q
  apt-get install -yq --no-install-recommends --no-upgrade nodejs
  # Adds to the list of repositories that update automatically.
  echo 'Unattended-Upgrade::Origins-Pattern { "site=deb.nodesource.com"; };' \
    > /etc/apt/apt.conf.d/52nodesource-upgrades
fi

echo "==> Users"
id "$APP" &>/dev/null || useradd --system --home-dir /nonexistent --shell /usr/sbin/nologin "$APP"
id "$DEPLOY_USER" &>/dev/null || useradd --create-home --shell /bin/bash "$DEPLOY_USER"

install -d -m 755 -o "$DEPLOY_USER" -g "$DEPLOY_USER" "/srv/$APP" "/srv/$APP/releases"
install -m 755 "$HERE/receive-release.sh" "$RECEIVE"

# Root owns the key file so the deploy user can't loosen its own restrictions.
ssh_dir="/home/$DEPLOY_USER/.ssh"
install -d -m 755 -o root -g root "$ssh_dir"
echo "restrict,command=\"$RECEIVE\" $DEPLOY_KEY" > "$ssh_dir/authorized_keys"
chmod 644 "$ssh_dir/authorized_keys"

sudoers="$(mktemp)"
trap 'rm -f "$sudoers"' EXIT
echo "$DEPLOY_USER ALL=(root) NOPASSWD: /usr/bin/systemctl restart $APP.service" > "$sudoers"
visudo -cqf "$sudoers" || die "generated sudoers rule failed validation"
install -m 440 "$sudoers" "/etc/sudoers.d/$APP"

echo "==> App service"
install -d -m 700 "/etc/$APP"
if [ ! -f "/etc/$APP/env" ]; then
  (umask 077 && printf 'API_URL=http://127.0.0.1:8000\nAPI_KEY=\n' > "/etc/$APP/env")
fi
install -m 644 "$HERE/$APP.service" "/etc/systemd/system/$APP.service"
systemctl daemon-reload
systemctl enable "$APP.service"

echo "==> Images"
if ! command -v setfacl >/dev/null; then
  apt-get update -q
  apt-get install -yq --no-install-recommends --no-upgrade acl
fi
# Lets nginx pass through these folders without listing them. Adding it to the
# sportdb group instead would let it read the database password.
setfacl -m u:www-data:--x /srv/sportdb /srv/sportdb/shared /srv/sportdb/shared/site "$IMAGES"
for dir in flags kits logos venues; do
  if [ ! -d "$IMAGES/$dir" ]; then
    echo "WARNING: $IMAGES/$dir is missing, so those images won't load" >&2
  elif [ -n "$(find "$IMAGES/$dir" \( -type d ! -perm -o=rx -o -type f ! -perm -o=r \) -print -quit)" ]; then
    echo "WARNING: nginx can't read everything in $IMAGES/$dir. Fix with: chmod -R o+rX $IMAGES/$dir" >&2
  fi
done

echo "==> nginx"
add_site() { # <site name> <template>
  # Certbot edits these files, so never overwrite an existing one.
  if [ ! -f "/etc/nginx/sites-available/$1" ]; then
    sed "s/__DOMAIN__/$DOMAIN/g" "$HERE/$2" > "/etc/nginx/sites-available/$1"
  fi
  ln -sfn "/etc/nginx/sites-available/$1" "/etc/nginx/sites-enabled/$1"
  if ! nginx -t; then
    rm -f "/etc/nginx/sites-enabled/$1"
    die "nginx rejected $1, so it was disabled. Other sites are unaffected"
  fi
}
add_site "$APP" nginx.conf
add_site "$APP-assets" nginx-assets.conf
# Reload, not restart: the API's connections aren't dropped.
systemctl reload nginx

echo
echo "Done. Now set API_KEY in /etc/$APP/env, then carry on with README.md."
