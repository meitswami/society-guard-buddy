#!/usr/bin/env bash
# One-time setup of the Brandzaha VPS for the Kutumbika web app (Ubuntu / Debian).
# Usage (as root or with sudo):  sudo bash setup-server.sh kutumbika.brandzaha.in you@email.com deploy
#   $1 domain  (DNS A/AAAA record must already point at this server)
#   $2 email   (Let's Encrypt notices)
#   $3 deploy user that GitHub Actions logs in as (default: deploy)
set -euo pipefail

DOMAIN="${1:?domain required, e.g. app.kutumbika.in}"
EMAIL="${2:?email required for Lets Encrypt certificates}"
DEPLOY_USER="${3:-deploy}"
WEB_ROOT=/var/www/kutumbika
HERE="$(cd "$(dirname "$0")" && pwd)"

# This server already hosts other sites: stop before changing anything if a different web server owns port 80.
if [ "$(id -u)" -ne 0 ]; then echo "Run this with sudo."; exit 1; fi
PORT80="$(ss -ltnpH 'sport = :80' 2>/dev/null || true)"
if [ -n "$PORT80" ] && ! grep -q nginx <<<"$PORT80"; then
  echo "Port 80 is used by something other than nginx. Nothing was changed. Details:"
  echo "$PORT80"
  echo "If this is Docker or a reverse proxy, use deploy/vps/docker-compose.yml behind it instead."
  exit 1
fi
OTHER="$(grep -rlF "$DOMAIN" /etc/nginx/sites-enabled/ /etc/nginx/conf.d/ 2>/dev/null | grep -v '/kutumbika.conf$' || true)"
if [ -n "$OTHER" ]; then
  echo "Another nginx file already mentions $DOMAIN. Nothing was changed. Remove or rename it first:"
  echo "$OTHER"
  exit 1
fi

echo "==> Installing nginx, certbot, rsync"
apt-get update -y
# --no-upgrade: do not touch versions other sites on this server already rely on.
apt-get install -y --no-upgrade nginx rsync
if ! command -v certbot >/dev/null 2>&1; then
  apt-get install -y certbot python3-certbot-nginx
fi

echo "==> Deploy user '$DEPLOY_USER'"
if ! id "$DEPLOY_USER" >/dev/null 2>&1; then
  adduser --disabled-password --gecos "" "$DEPLOY_USER"
fi
mkdir -p "/home/$DEPLOY_USER/.ssh"
touch "/home/$DEPLOY_USER/.ssh/authorized_keys"
chmod 700 "/home/$DEPLOY_USER/.ssh"; chmod 600 "/home/$DEPLOY_USER/.ssh/authorized_keys"
chown -R "$DEPLOY_USER:$DEPLOY_USER" "/home/$DEPLOY_USER/.ssh"

echo "==> Web root $WEB_ROOT"
mkdir -p "$WEB_ROOT/releases"
if [ ! -e "$WEB_ROOT/current" ]; then
  mkdir -p "$WEB_ROOT/releases/initial"
  echo "<!doctype html><title>Kutumbika</title><p>Waiting for the first deploy…</p>" > "$WEB_ROOT/releases/initial/index.html"
  ln -sfn "$WEB_ROOT/releases/initial" "$WEB_ROOT/current"
fi
# Only the release folders belong to the deploy user; anything else in here (e.g. a panel's files) is left alone.
chown "$DEPLOY_USER:$DEPLOY_USER" "$WEB_ROOT"
chown -h "$DEPLOY_USER:$DEPLOY_USER" "$WEB_ROOT/current"
chown -R "$DEPLOY_USER:$DEPLOY_USER" "$WEB_ROOT/releases"

echo "==> nginx site for $DOMAIN"
sed "s/app.example.com/$DOMAIN/g" "$HERE/nginx/kutumbika.conf" > /etc/nginx/sites-available/kutumbika.conf
ln -sfn /etc/nginx/sites-available/kutumbika.conf /etc/nginx/sites-enabled/kutumbika.conf
[ -e /proc/net/if_inet6 ] || sed -i '/listen \[::\]/d' /etc/nginx/sites-available/kutumbika.conf
if ! nginx -t; then
  # Never leave a broken file enabled: it would block the next reload of every other site.
  rm -f /etc/nginx/sites-enabled/kutumbika.conf
  echo "nginx rejected the configuration, so the new site was switched off again. Other sites are unaffected."
  exit 1
fi
systemctl reload nginx

echo "==> HTTPS certificate"
certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos --keep-until-expiring -m "$EMAIL" --redirect

AUTH_KEYS="/home/$DEPLOY_USER/.ssh/authorized_keys"
echo
if grep -q 'kutumbika-github-deploy$' "$AUTH_KEYS"; then
  echo "Done. A GitHub deploy key already exists. To make a new one, delete the"
  echo "'kutumbika-github-deploy' line from $AUTH_KEYS and run this again."
else
  KEYDIR="$(mktemp -d)"
  trap 'rm -rf "$KEYDIR"' EXIT
  ssh-keygen -q -t ed25519 -C kutumbika-github-deploy -N "" -f "$KEYDIR/key"
  cat "$KEYDIR/key.pub" >> "$AUTH_KEYS"
  echo "Done. Add this private key as the GitHub secret VPS_SSH_KEY (whole block, both marker lines)."
  echo "Do not send it in chat or email. It is not kept on this server."
  echo
  cat "$KEYDIR/key"
  echo
fi
echo "Then run the 'Deploy web to VPS' workflow - see docs/deploy/VPS-MIGRATION.md"
