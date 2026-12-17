#!/usr/bin/env bash
# Redeploy the song panel on the VPS from origin/main.
# Run as the sethdrums user: /var/www/sethdrums-panel/deploy/deploy.sh
set -euo pipefail

APP_DIR=/var/www/sethdrums-panel
SERVICE=sethdrums-panel
BRANCH="${1:-main}"

cd "$APP_DIR"
set -a; . /etc/sethdrums/doppler.env; set +a

git fetch --quiet origin "$BRANCH"
git checkout --quiet "$BRANCH"
git reset --quiet --hard "origin/$BRANCH"

pnpm install --frozen-lockfile
# NEXT_PUBLIC_* values are baked in at build time, so the build runs with the
# production secrets too. DEPLOYMENT_ID makes open tabs reload after a deploy.
DEPLOYMENT_ID="$(git rev-parse HEAD)" doppler run -- pnpm build

sudo systemctl restart "$SERVICE"

for i in $(seq 1 30); do
  if curl -fsS -o /dev/null http://127.0.0.1:3001/; then
    echo "Deployed $(git rev-parse --short HEAD); panel is answering on :3001."
    exit 0
  fi
  sleep 2
done
echo "Panel did not answer on :3001 after 60s. Check: journalctl -u $SERVICE -n 100" >&2
exit 1
