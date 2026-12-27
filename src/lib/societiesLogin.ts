import { supabase } from '@/integrations/supabase/client';

export type LoginSociety = { id: string; name: string; city?: string | null };

/**
 * Societies for a login code, or for at least three letters of a name. The server returns five at
 * most, so nobody can read the full list before logging in. Throws when the request fails.
 */
export async function findSociety(query: string): Promise<LoginSociety[]> {
  const { data, error } = await supabase.rpc('app_find_society' as never, { p_query: query } as never);
  if (error) throw new Error(error.message);
  return (data as unknown as LoginSociety[] | null) ?? [];
}
