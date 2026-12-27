# Moving the web app from Vercel to the Brandzaha VPS

The web app is a static React/Vite build, so the VPS only needs **nginx** to serve it. The database is moved separately: see [SUPABASE-SELF-HOST.md](./SUPABASE-SELF-HOST.md).
Vercel can keep running until the new domain works, so there is no downtime.

Files in this repo:

| File | Purpose |
|---|---|
| `deploy/vps/setup-server.sh` | One-time server setup: nginx, Let's Encrypt HTTPS, deploy user, release folders |
| `deploy/vps/nginx/kutumbika.conf` | nginx site: SPA fallback (same as `vercel.json`), caching, `.wasm`/`.tflite` MIME types for the AI kiosk, security headers |
| `.github/workflows/deploy-web-vps.yml` | Builds the app and deploys it on every push to `main` (or a manual run). Keeps 5 releases for rollback |
| `deploy/vps/Dockerfile`, `docker-compose.yml` | Alternative if the VPS already runs everything in Docker behind a reverse proxy |

## 1. DNS (done)
The A record `kutumbika.brandzaha.in` → `187.127.185.243` already exists.

## 2. Register the project in the VPS Panel (optional)
Panel → **Projects → New project**:

| Field | Value |
|---|---|
| Folder name | `kutumbika` (creates `/var/www/kutumbika`) |
| Display name | `Kutumbika - Ghar jaisa pariwar` |
| Description | `Society Management System` |
| GitHub repository | `https://github.com/meitswami/society-guard-buddy` (private repo: add the panel's deploy key in GitHub → Settings → Deploy keys first, or leave empty) |
| Port | **clear it**. The web app is a static site served by nginx; port 3004 is not needed |

## 3. Set up the server (once)
Open a root terminal on the VPS (SSH, or the hosting panel's browser terminal) and run:
```bash
git clone --depth 1 https://github.com/meitswami/society-guard-buddy /tmp/kutumbika-setup
sudo bash /tmp/kutumbika-setup/deploy/vps/setup-server.sh kutumbika.brandzaha.in you@example.com deploy
```
It stops before changing anything if port 80 belongs to something other than nginx, or if another nginx file already
uses this domain. Otherwise it writes `/etc/nginx/sites-available/kutumbika.conf` with `root /var/www/kutumbika/current`,
gets the Let's Encrypt certificate, creates the `deploy` user and prints a private deploy key. Other sites and the
panel's own files are not changed.

## 4. GitHub settings (Settings → Secrets and variables → Actions)
**Required secret:** `VPS_SSH_KEY` = the private key that the script printed.

**Optional secrets**

| Name | When |
|---|---|
| `VITE_FIREBASE_VAPID_KEY` | needed for web push; copy from Vercel → Project → Settings → Environment Variables |
| `VITE_RECAPTCHA_ENTERPRISE_SITE_KEY`, `VITE_RECAPTCHA_ASSESSMENT_STRICT` | copy from Vercel if set there |
| `VPS_HOST`, `VPS_USER`, `VPS_PORT`, `VPS_KNOWN_HOSTS` | only if different from `187.127.185.243`, `deploy`, 22 |
| other `VITE_*` | only to override the public values in the workflow |

**Optional variables**: `VPS_PATH` (default `/var/www/kutumbika`), `VPS_PUBLIC_URL` (default `https://kutumbika.brandzaha.in`, used for the health check).

## 5. First deploy
GitHub → Actions → **Deploy web to VPS** → *Run workflow*. After that, every push to `main` deploys automatically.

The database can move to the VPS as well: see [SUPABASE-SELF-HOST.md](./SUPABASE-SELF-HOST.md).

## 6. Settings that use the domain (do these before switching users over)
1. **Firebase → Authentication → Settings → Authorized domains**: add `kutumbika.brandzaha.in`. Phone OTP login fails without it.
2. **reCAPTCHA Enterprise key** (Google Cloud → Security → reCAPTCHA): add the new domain to the key's domain list.
3. **Supabase → Edge Functions → Secrets**: set `PUBLIC_SITE_URL=https://kutumbika.brandzaha.in`, then redeploy `cashfree-init-order`. Cashfree returns users to this URL after paying for a new-society signup.
4. **Google Cloud → APIs & Services → Credentials**: if the browser API key has *HTTP referrer* restrictions, add `https://kutumbika.brandzaha.in/*`.
5. Mobile app: set `WEB_APP_URL=https://kutumbika.brandzaha.in` in `mobile/.env` (or the `APP_ENV` CI secret). The app opens legal pages and signup there.

## 7. Switch over
Open `https://kutumbika.brandzaha.in`, then test: login (password + OTP), the AI kiosk camera and mic, a Cashfree test signup, and push notifications.
When everything works, point any old links to the new domain. Then remove the Vercel project, or leave it redirecting.

## Rollback
```bash
ssh deploy@kutumbika.brandzaha.in 'cd /var/www/kutumbika && ls -1dt releases/*/'   # list releases
ssh deploy@kutumbika.brandzaha.in 'cd /var/www/kutumbika && ln -sfn releases/<older-id> current.next && mv -Tf current.next current'
```

## Docker alternative
```bash
cp .env.example deploy/vps/.env   # fill the VITE_* values
docker compose -f deploy/vps/docker-compose.yml up -d --build   # serves on 127.0.0.1:8088
```
Point your existing reverse proxy (nginx / Caddy / Traefik) at `127.0.0.1:8088`.
