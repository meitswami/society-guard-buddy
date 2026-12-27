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

1. Back up the database and apply `20261226150000_server_side_login.sql`: `sudo bash $K update` does both (see [TABLE-ACCESS.md](./TABLE-ACCESS.md)). Old clients keep working.
2. Deploy the web app and release the mobile app. They need step 1: without it, password login fails.
3. Check that every role can log in on the new clients.
4. Run `sudo bash $K erase-passwords` once.

   It erases the plain-text passwords and the readable superadmin TOTP secret. **It cannot be undone**, and older mobile builds can no longer log in with a password. It stops without erasing anything if a login has no stored hash.
5. Change every password that was ever readable, starting with the superadmin, and set up the superadmin authenticator again.

Until step 4 is run, the plain-text passwords are still readable with the public API key.

Backups: `backup-export` does not include the `private` schema. After step 4, use the server's nightly backups to keep logins restorable.

Checks: `supabase/tests/login_security.sql`, on a local or staging database.

## Phase 2

This phase alone leaves the tables readable and writable with the public API key. [TABLE-ACCESS.md](./TABLE-ACCESS.md) closes them, and moves the phone, fingerprint and reset checks into the database too.
