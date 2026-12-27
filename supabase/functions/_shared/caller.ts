/**
 * Who is calling an Edge Function that works with the service role.
 *
 * The apps' own login is tied to the caller's Supabase identity in the database (migration
 * 20261226190000). Until the tables are closed (`private.lock_tables()`), callers without a
 * login are still let through, so older app versions keep working.
 */

type Kind = 'admin' | 'guard' | 'resident' | 'superadmin';

export type Caller = {
  kind: Kind | null;
  subject_id: string | null;
  society_id: string | null;
  flat_number: string | null;
};

type Db = {
  auth: { getUser(token: string): Promise<{ data: { user: { id: string } | null } }> };
  // deno-lint-ignore no-explicit-any
  rpc(name: string, args: Record<string, unknown>): PromiseLike<{ data: any; error: any }>;
};

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers':
    'authorization, x-client-info, apikey, content-type, x-supabase-client-platform, x-supabase-client-platform-version, x-supabase-client-runtime, x-supabase-client-runtime-version',
};

const refuse = (status: number, error: string) =>
  new Response(JSON.stringify({ error }), { status, headers: { ...corsHeaders, 'Content-Type': 'application/json' } });

const bearer = (req: Request) => req.headers.get('authorization')?.replace(/^Bearer\s+/i, '').trim() ?? '';

/** The caller's Supabase user id, or null for the public key. `db` must use the service role. */
export async function callerUid(req: Request, db: Db): Promise<string | null> {
  const token = bearer(req);
  if (token.split('.').length !== 3) return null;
  const { data } = await db.auth.getUser(token);
  return data.user?.id ?? null;
}

/**
 * Returns a refusal to send back, or the caller. `body.society_id` must be the caller's own
 * society and is filled in when missing. Superadmins, other Edge Functions (service role key) and
 * the database (internal key) may act for every society.
 */
export async function checkCaller(
  req: Request,
  db: Db,
  serviceKey: string,
  body: { society_id?: string | null },
  allowed: Kind[],
): Promise<Response | Caller | null> {
  if (serviceKey && bearer(req) === serviceKey) return null;
  const internalKey = req.headers.get('x-internal-key');
  if (internalKey) {
    const { data } = await db.rpc('app_service_key_ok', { p_key: internalKey });
    if (data === true) return null;
  }

  const { data: session, error } = await db.rpc('app_service_session', { p_uid: await callerUid(req, db) });
  if (error || !session) {
    console.error('[caller]', error);
    return refuse(503, 'Could not check who is calling');
  }
  if (session.kind === 'superadmin') return session as Caller;
  if (!session.kind) return session.locked ? refuse(401, 'Please log in again') : null;
  if (!session.locked) return session as Caller;
  if (!allowed.includes(session.kind)) return refuse(403, 'Not allowed');
  if (body.society_id && body.society_id !== session.society_id) return refuse(403, 'Not allowed for this society');
  body.society_id = session.society_id;
  return session as Caller;
}
