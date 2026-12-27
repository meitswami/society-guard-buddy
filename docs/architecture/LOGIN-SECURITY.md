# Login security

## How login works now

Clients no longer read stored passwords. They call database functions, which compare against bcrypt hashes kept in the `private` schema. The API does not expose that schema.

| Function | Used for |
|----------|----------|
| `app_login_admin`, `app_login_guard`, `app_login_resident`, `app_login_superadmin` | Password login. Returns `{status, row}` without any secret. |
| `app_verify_superadmin_totp` | Authenticator code check for the superadmin |
| `app_verify_password` | Re-entering the password before a sensitive action |
| `app_change_password` | Changing your own password. A resident's change covers the whole flat. |

- Triggers on `admins`, `guards`, `resident_users` and `super_admins` hash every password that is written, so resets and new accounts work as before.
- A society signup keeps the new admin's password only until the society is created.
- A new household login saved with a blank password gets the flat's shared password.
- After 10 wrong attempts within 15 minutes, the account refuses logins until the 15 minutes are over.
- Admins can reset a guard's or flat's password but can no longer view the current one.

Client code: `src/lib/appLogin.ts` (web) and `mobile/lib/services/auth_service.dart`.

## Rollout order

1. Back up the database.
2. Apply `20261226150000_server_side_login.sql`. Old clients keep working.
3. Deploy the web app and release the mobile app. They need step 2: without it, password login fails.
4. Check that every role can log in on the new clients.
5. Run this once in the Supabase SQL editor:

   ```sql
   SELECT private.retire_plaintext_credentials();
   ```

   It erases the plain-text passwords and the readable superadmin TOTP secret. **It cannot be undone**, and older mobile builds can no longer log in with a password. It stops without erasing anything if a login has no stored hash.
6. Change every password that was ever readable, starting with the superadmin, and set up the superadmin authenticator again.

Until step 5 is run, the plain-text passwords are still readable with the public API key.

Backups: `backup-export` does not include the `private` schema. After step 5, use Supabase's own database backups to keep logins restorable.

Checks: `supabase/tests/login_security.sql`, on a local or staging database.

## Still open (phase 2)

Most tables still have `USING (true)` policies. Anyone with the public API key can read and change their rows, including visitors and finance, and can still overwrite a password or add an admin. OTP and fingerprint logins, and the email password reset, are also checked only in the client.

Closing this needs the server to know who is calling: give each login a real Supabase session, then replace the open policies with ones limited to the caller's society and role.
