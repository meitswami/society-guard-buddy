import { supabase } from '@/integrations/supabase/client';

export type LoginSocietyRow = { id: string; name: string };

/**
 * Same ordering as superadmin dashboard: active societies A–Z by name.
 * Throws when the request fails, so callers can show an error instead of an empty list.
 */
export async function fetchActiveSocietiesByName(): Promise<LoginSocietyRow[]> {
  const { data, error } = await supabase.rpc('app_login_societies' as never);
  if (error) throw new Error(error.message || 'Could not load societies');
  return (data as unknown as LoginSocietyRow[] | null) ?? [];
}

export type LoginFlatRow = { id: string; flat_number: string };

/** Flat numbers for the login screen. Nothing else about a flat is readable before login. */
export async function fetchLoginFlats(societyId: string): Promise<LoginFlatRow[]> {
  const { data, error } = await supabase.rpc('app_login_flats' as never, { p_society_id: societyId } as never);
  if (error) console.error('[app_login_flats]', error.message);
  return (data as unknown as LoginFlatRow[] | null) ?? [];
}

const wait = (ms: number) => new Promise((r) => setTimeout(r, ms));

/**
 * Login screens: retry a few times with backoff. The first request from a freshly
 * opened Android WebView / PWA often fails while the network is still coming up.
 */
export async function fetchActiveSocietiesWithRetry(attempts = 4): Promise<LoginSocietyRow[]> {
  let lastError: unknown = null;
  for (let i = 0; i < attempts; i++) {
    try {
      const rows = await fetchActiveSocietiesByName();
      if (rows.length > 0 || i === attempts - 1) return rows;
    } catch (e) {
      lastError = e;
      console.warn(`[societies] load attempt ${i + 1} failed`, e);
    }
    await wait(800 * 2 ** i);
  }
  throw lastError instanceof Error ? lastError : new Error('Could not load societies');
}
