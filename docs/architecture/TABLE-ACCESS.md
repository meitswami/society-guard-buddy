# Who can read and write which table

Migration `20261226190000_private_tables.sql` limits every table to people who are logged in, and each login to its own society. It builds on [LOGIN-SECURITY.md](./LOGIN-SECURITY.md).

## How it works

1. Every device signs in to Supabase **anonymously**, which gives it an identity (`auth.uid()`) but no access.
2. A login function (`app_login_*`) checks the password, verified phone or fingerprint key, and records in `private.app_sessions` who that device now is.
3. The table rules ask the database who is calling: role, society and flat.

| Who | Sees and changes |
|-----|------------------|
| Nobody logged in | Branding, translated texts; up to 5 societies that match a search (see below) |
| Resident | Shared society content; the own flat's visitors, payments, notifications, votes and family |
| Guard | Gate work of the own society |
| Admin | Everything of the own society |
| Superadmin | Everything |

The exact rule for each table is in the `private.set_access(...)` calls of the migration. Edge Functions that use the service role check their caller with `supabase/functions/_shared/caller.ts`.

Client code: `src/lib/deviceSession.ts` and `src/lib/appLogin.ts` (web), `mobile/lib/core/supabase/device_session.dart` and `mobile/lib/services/auth_service.dart`.

## Finding the society and flat before login

Migration `20261227160000_private_login_lists.sql`. The server never hands out the list of societies or flats:

- **OTP, resident:** `app_my_flats()` returns the flats that the verified number is registered on, in any society. `app_login_phone` accepts only one of those. Other numbers are told to ask the admin.
- **Password, resident:** the person finds the society and types the flat number. A flat that does not exist gets the same answer, and the same limit on attempts, as a wrong password.
- **Guard and admin:** they find the society, then log in.
- **Finding a society:** `app_find_society()` needs its login code, or at least 3 letters of its name, and returns 5 at most. Admins see the login code under *Settings → Society address*.

One phone can have a login on several flats. Choosing another flat means logging in again.

## Requirements

- **Anonymous sign-ins on.** Hosted: *Authentication → Sign In / Providers*. Self-hosted: `GOTRUE_EXTERNAL_ANONYMOUS_USERS_ENABLED=true`. They are limited per IP address, so raise the limit if many people share one society Wi-Fi (self-hosted: `GOTRUE_RATE_LIMIT_ANONYMOUS_USERS`).
- **`verify-phone-login` deployed**, with the secret `FIREBASE_PROJECT_ID` or `FIREBASE_SERVICE_ACCOUNT_JSON`. OTP login does not work without it.
- All other changed Edge Functions deployed too.

## Rollout order

`K` is `/var/www/kutumbika/backend/deploy/supabase/kutumbika-supabase.sh` on the server.

1. `sudo bash $K update` backs up, applies `20261226150000_server_side_login.sql`, `20261226190000_private_tables.sql` and `20261227160000_private_login_lists.sql`, and updates the Edge Functions. Nothing changes for users yet: the rules let everyone through while the tables are "open".
2. Release the web app and the mobile app, and check every role's login. These versions do not work without step 1.
3. When people have updated, close the tables: `sudo bash $K lock-tables`. To undo at any time: `sudo bash $K unlock-tables`.

   `lock_tables()` stops with a message if a table still has an open rule, for example one added later.
4. Then erase the plain-text passwords (step 4 in LOGIN-SECURITY.md).

App versions from before this change show no data once the tables are closed.

## What people will notice

- Everyone logs in once more after the tables are closed.
- Fingerprint login has to be set up once more on each device.
- Changing a password logs out the person's other devices and removes their fingerprints.
- After an OTP, a phone that is not registered on any flat is told to ask the admin. Before, any phone could join any flat.
- The login page no longer lists societies and flats.
- "Forgot password" asks the society's admin for a new password. The emailed code never worked, because its Edge Function does not exist.

## Adding a table

Add its rule with `private.set_access('public.my_table', read, insert, update, delete)` in the same migration, and a case in `supabase/tests/table_access.sql`.

Checks: `supabase/tests/table_access.sql`, on a local or staging database without real data.

## Not covered

- Files in public storage buckets can be opened by anyone who has the exact address.
- Residents can read the full member records of their society, including ID photos.
- What an admin's role may do inside the society is still decided in the app only.
- `kiosk-assistant` does not check its caller.
