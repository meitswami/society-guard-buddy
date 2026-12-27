import { supabase } from '@/integrations/supabase/client';

/**
 * The device's identity in the database. Every device signs in to Supabase anonymously; the
 * `app_login_*` functions then tie that identity to the person who logged in, and the table
 * rules go by it. See docs/architecture/TABLE-ACCESS.md.
 */

export type ServerSession = {
  /** True once the tables are closed to devices without a login. */
  locked: boolean;
  kind: 'admin' | 'guard' | 'resident' | 'superadmin' | null;
  subject_id: string | null;
  society_id: string | null;
};

let signingIn: Promise<boolean> | null = null;

/** False when no identity could be made. While the tables are open, password logins still work. */
export function ensureDeviceSession(): Promise<boolean> {
  signingIn ??= (async () => {
    const { data } = await supabase.auth.getSession();
    if (data.session) return true;
    const { error } = await supabase.auth.signInAnonymously();
    if (error) console.error('[device session]', error.message);
    return !error;
  })().finally(() => {
    signingIn = null;
  });
  return signingIn;
}

/** Forgets the login on the server. The device keeps its identity for the next one. */
export async function endServerSession(): Promise<void> {
  const { error } = await supabase.rpc('app_logout' as never);
  if (error) console.error('[app_logout]', error.message);
}

/**
 * False when a login remembered on this device no longer counts on the server, so the person has
 * to log in again: tables were closed since, the password changed, or the login was deleted.
 */
export async function isStillLoggedIn(kind: ServerSession['kind']): Promise<boolean> {
  const { data, error } = await supabase.rpc('app_current_session' as never);
  // Keep people logged in through a network problem; without a session they see no data anyway.
  if (error || !data) return true;
  const session = data as unknown as ServerSession;
  return !session.locked || session.kind === kind;
}
