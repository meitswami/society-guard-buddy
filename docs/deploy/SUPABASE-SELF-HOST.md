# Move the backend from Supabase cloud to the Brandzaha VPS

This moves the database, files, Edge Functions and realtime from the cloud project `cyydprpucjeiscetrdfa` to a
self-hosted Supabase on the VPS. The apps keep working the same way: only their Supabase address and public key change.

| Item | Value |
|---|---|
| Web app | `https://kutumbika.brandzaha.in` |
| New API and dashboard | `https://kutumbika-api.brandzaha.in` |
| Script | `/var/www/kutumbika/backend/deploy/supabase/kutumbika-supabase.sh` |
| Installed in | `/opt/kutumbika-supabase` |
| Backups | `/var/backups/kutumbika`, nightly at 02:30 server time, kept for 14 days |

The "Deploy web to VPS" workflow puts the script and the Edge Functions on the server, so the server never needs to
read the (private) repository. Run the script as root.

> **After the move, uptime, security updates and backups are ours.** The nightly backup is on the same server, so copy
> `/var/backups/kutumbika` somewhere else regularly. It holds personal data and all keys: keep the copy private.

## 0. Before you start
1. **DNS:** A record `kutumbika-api` in `brandzaha.in` → `187.127.185.243`.
2. **Server:** at least 2.5 GB of available memory and 15 GB of free disk. The script checks this first.
3. **From the old Supabase project:**
   - Connect → **Session pooler** connection string
   - the database password (Project Settings → Database; resetting it does not affect the app)
   - the `service_role` or a secret key (Project Settings → API Keys)
4. **Edge Function secrets.** Supabase does not show saved values again, only their names (Edge Functions → Secrets).
   Take the values from your own notes, or create new ones in Firebase, Meta (WhatsApp), Cashfree, Resend and Cloudflare.
   For the AI kiosk (free): Cloudflare dashboard → **Workers AI** → **Use REST API** → **Create a Workers AI API Token**.
   The token is `CLOUDFLARE_AI_TOKEN`; the Account ID on the same page is `CLOUDFLARE_ACCOUNT_ID`.

In the steps below:
```bash
K=/var/www/kutumbika/backend/deploy/supabase/kutumbika-supabase.sh
```

## 1. Install (the live app is not affected)
```bash
sudo bash $K install kutumbika-api.brandzaha.in you@example.com
```
It stops before changing anything if memory, disk, DNS, the port or an existing Supabase would be a problem. It uses its own
nginx file and listens only on `127.0.0.1:8100`; the database port is not opened at all.

## 2. Edge Function secrets
```bash
sudo bash $K secrets
```
It asks for each value and does not show what you type. For `FIREBASE_SERVICE_ACCOUNT_JSON`, first put the JSON file on
the server and type its path; delete the file afterwards.

## 3. Trial copy (the cloud project is only read)
```bash
sudo bash $K copy
```
It asks for the three values from step 0, copies everything, rewrites file addresses that point at the old project, and
compares the row count of every table and the number of files. It can be repeated; each run replaces what is on the server.
Scheduled jobs stay off, so residents are not billed or notified twice. **Do not test with real residents' phones:** a visitor
request made on the new server sends a real notification once the Firebase secret is set.

## 4. Go live
Choose a quiet time. The app is offline from this command until the new web version is deployed.
```bash
sudo bash $K go-live
```
It closes the old project (its data stays), makes the final copy, checks it, switches the scheduled jobs on and makes a
backup. If anything fails, it opens the old project again by itself.

Then:
1. **Web:** change the default `VITE_SUPABASE_URL` and `VITE_SUPABASE_PUBLISHABLE_KEY` in
   `.github/workflows/deploy-web-vps.yml` and merge. If GitHub secrets with those names exist, update them instead: they win.
2. **Vercel:** send the old address to `https://kutumbika.brandzaha.in`, or it stops working.
3. **Payments:** nothing to change. Every order tells Cashfree the webhook address (docs/deploy/CASHFREE.md).
4. **Mobile:** put the new `SUPABASE_URL` and `SUPABASE_ANON_KEY` in the `APP_ENV` GitHub secret before the next build.
5. Test login, a visitor entry with approval, a file upload, a payment and a notification.

Keep the cloud project for a few weeks, then delete it. Also delete `/opt/kutumbika-supabase/.cloud`, which holds its password.

## Going back
```bash
sudo bash $K undo-go-live
```
It opens the cloud project again; then deploy the web app with the old values. Data entered after go-live exists only on the
VPS, so go back early or not at all.

## Everyday use
| Task | Command |
|---|---|
| State, memory use, public key | `sudo bash $K status` |
| Backup now | `sudo bash $K backup` |
| Backup of the cloud project | `sudo bash $K backup-cloud` (one archive in `/root` with the database as SQL and the stored files; the cloud project is only read) |
| Restore | `sudo bash $K restore /var/backups/kutumbika/<folder>` (saves the current state first) |
| New database changes and Edge Function code, after a deploy | `sudo bash $K update` (backs up first, runs each change once, then updates the functions) |
| Only logged-in people may read the data | `sudo bash $K lock-tables`, undo with `unlock-tables` (see [TABLE-ACCESS.md](../architecture/TABLE-ACCESS.md)) |
| Erase the readable copies of passwords | `sudo bash $K erase-passwords` (cannot be undone, see [LOGIN-SECURITY.md](../architecture/LOGIN-SECURITY.md)) |
| Logs | `cd /opt/kutumbika-supabase && sudo docker compose logs --tail 100 functions` |

New files in `supabase/migrations` reach the server with the web deploy and are run by `update`, no longer in the cloud
project's SQL editor. The database keeps the list of those already run in `supabase_migrations.schema_migrations`.
