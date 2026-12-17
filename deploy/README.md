# Running the panel and the bot on a VPS

Both apps move off Render onto a VPS with Apache and cloudflared, each as its
own systemd service:

| App | Repo | Dir | Port (loopback) | systemd unit | Public |
| --- | --- | --- | --- | --- | --- |
| Song panel | sethdrums-frontend | `/var/www/sethdrums-panel` | 3001 | `sethdrums-panel` | `panel.sethdrums.tv` |
| Chat bot | sethdrums-chat-bot | `/var/www/sethdrums-bot` | 3002 | `sethdrums-bot` | none (health check only) |

Nothing else moves. Turso, Redis, Auth0, Pusher and the queue Worker are
external services, and the hostname stays `panel.sethdrums.tv`, so Auth0 needs
no changes. Check that 3001 and 3002 are free first: `sudo ss -ltnp | grep -E ':300[12]'`.

## 1. One-time server setup

Both apps run as their own system user, `tbi`, so they're kept apart from
anything else on the box: they can't read other apps' files or secrets, and
other apps can't read theirs.

```bash
# Dedicated user, no password and no sudo
sudo adduser --disabled-password --gecos "Client apps" tbi
sudo mkdir -p /var/www/sethdrums-panel /var/www/sethdrums-bot
sudo chown tbi:tbi /var/www/sethdrums-panel /var/www/sethdrums-bot

# Node 22 + pnpm
node -v                      # must be v22.x
sudo corepack enable && corepack prepare pnpm@latest --activate

# Bun for the bot, as the tbi user
sudo -iu tbi bash -c 'curl -fsSL https://bun.sh/install | bash'

# Doppler CLI (https://docs.doppler.com/docs/install-cli), Debian 11+/Ubuntu 22.04+
sudo apt-get update && sudo apt-get install -y apt-transport-https ca-certificates curl gnupg
curl -sLf --retry 3 --tlsv1.2 --proto "=https" 'https://packages.doppler.com/public/cli/gpg.DE2A7741A397C129.key' \
  | sudo gpg --dearmor -o /usr/share/keyrings/doppler-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/doppler-archive-keyring.gpg] https://packages.doppler.com/public/cli/deb/debian any-version main" \
  | sudo tee /etc/apt/sources.list.d/doppler-cli.list
sudo apt-get update && sudo apt-get install -y doppler
doppler --version

# Sign in once as yourself (prints a link and code to approve in the browser;
# pick the workplace that has pepega-panel).
doppler login

# Mint a read-only service token for pepega-panel/prd straight into the
# env file the units and deploy scripts read. Nothing to copy by hand.
sudo mkdir -p /etc/sethdrums
echo "DOPPLER_TOKEN=$(doppler configs tokens create tbi-server --project pepega-panel --config prd --plain)" \
  | sudo tee /etc/sethdrums/doppler.env >/dev/null
sudo chown root:tbi /etc/sethdrums/doppler.env && sudo chmod 640 /etc/sethdrums/doppler.env

# Check the tbi user can read the secrets with it, then drop your own login
sudo -iu tbi bash -c 'set -a; . /etc/sethdrums/doppler.env; doppler secrets --only-names' | head
doppler logout --yes

# Let the tbi user restart only these two services
echo 'tbi ALL=(root) NOPASSWD: /usr/bin/systemctl restart sethdrums-panel, /usr/bin/systemctl restart sethdrums-bot' \
  | sudo tee /etc/sudoers.d/sethdrums && sudo visudo -cf /etc/sudoers.d/sethdrums
```

Clone both repos as the tbi user (it needs read access to the private
repos, e.g. a deploy key per repo):

```bash
sudo -iu tbi
git clone git@github.com:opti21/sethdrums-frontend.git /var/www/sethdrums-panel
git clone git@github.com:opti21/sethdrums-chat-bot.git  /var/www/sethdrums-bot
```

Install the units (the bot's unit is in the bot repo's `deploy/` folder):

```bash
sudo cp /var/www/sethdrums-panel/deploy/sethdrums-panel.service /etc/systemd/system/
sudo cp /var/www/sethdrums-bot/deploy/sethdrums-bot.service     /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable sethdrums-panel sethdrums-bot   # enable, don't start the bot yet
```

## 2. Build and start the panel (Render keeps serving)

```bash
sudo -iu tbi /var/www/sethdrums-panel/deploy/deploy.sh
curl -I http://127.0.0.1:3001/
```

## 3. Route `panel.sethdrums.tv` to it

The `sethdrums.tv` zone lives in Seth's Cloudflare account, not the account
that owns the server's existing tunnel, and a tunnel can only serve hostnames in its own
account. So the panel gets **its own tunnel in Seth's account**, run by a
second cloudflared service on the same server. Tunnels are free, so Seth's
account needs no card. It goes straight to :3001, so Apache isn't involved
(`apache-panel.sethdrums.tv.conf` is only for the case where Apache fronts it).

In Seth's Cloudflare account: **Zero Trust > Networks > Tunnels > Create a
tunnel** (Cloudflared), name it `sethdrums`. Under **Public hostnames**, add
`panel` . `sethdrums.tv` -> `HTTP` `localhost:3001`. The dashboard shows an
install token; on the server run it as its own unit so it can't touch the
server's existing tunnel:

```bash
sudo tee /etc/systemd/system/cloudflared-sethdrums.service >/dev/null <<'UNIT'
[Unit]
Description=cloudflared tunnel for panel.sethdrums.tv (Seth's Cloudflare account)
After=network-online.target sethdrums-panel.service
Wants=network-online.target

[Service]
EnvironmentFile=/etc/sethdrums/tunnel.env
User=tbi
ExecStart=/usr/bin/cloudflared --no-autoupdate tunnel run
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
echo 'TUNNEL_TOKEN=eyJ...' | sudo tee /etc/sethdrums/tunnel.env && sudo chown root:tbi /etc/sethdrums/tunnel.env && sudo chmod 640 /etc/sethdrums/tunnel.env
sudo systemctl daemon-reload
```

Don't start it yet: adding the public hostname is what moves DNS, so it is
the cutover (step 4). If the dashboard refuses because `panel` already has a
record, note the old record's value (that's the rollback) and delete it when
you're ready to cut over.

## 4. Cut over

1. **Panel:** `sudo systemctl enable --now cloudflared-sethdrums`, then save
   the `panel` public hostname in the tunnel. Cloudflare swaps the DNS record
   to the tunnel. The Zero Trust page should show the tunnel as Healthy.
2. **Bot:** suspend `pepega-chat` on Render, *then*
   `sudo systemctl start sethdrums-bot` and `journalctl -u sethdrums-bot -f`
   until it joins the channel. Two bots at once would answer every `!sr` twice.
3. Smoke test: sign in on panel.sethdrums.tv, open the mod panel, `!sr` a song
   in chat and watch it appear.
4. Leave `pepega-panel` running on Render for a few days, then suspend it.

## Rollback

- Panel: remove the tunnel's `panel` public hostname and put the old `panel`
  DNS record back in Seth's account.
- Bot: `sudo systemctl stop sethdrums-bot`, then resume `pepega-chat` on Render.

## Redeploying

Render auto-deployed on every merge to main; here it's one command per app:

```bash
sudo -iu tbi /var/www/sethdrums-panel/deploy/deploy.sh
sudo -iu tbi /var/www/sethdrums-bot/deploy/deploy.sh
```

Logs: `journalctl -u sethdrums-panel -f`, `journalctl -u sethdrums-bot -f`.
