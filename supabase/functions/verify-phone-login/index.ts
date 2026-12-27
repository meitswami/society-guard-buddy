import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import { createRemoteJWKSet, jwtVerify } from 'https://esm.sh/jose@5';
import { callerUid } from '../_shared/caller.ts';

/**
 * Second half of the OTP login. Firebase checked the SMS code in the app; this checks Firebase's
 * signed answer and records the phone for the calling device, so `app_login_phone` can trust it.
 *
 * Secret: FIREBASE_PROJECT_ID, or FIREBASE_SERVICE_ACCOUNT_JSON (already set for push).
 */

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers':
    'authorization, x-client-info, apikey, content-type, x-supabase-client-platform, x-supabase-client-platform-version, x-supabase-client-runtime, x-supabase-client-runtime-version',
};

const reply = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, 'Content-Type': 'application/json' } });

const googleKeys = createRemoteJWKSet(
  new URL('https://www.googleapis.com/service_accounts/v1/jwk/securetoken@system.gserviceaccount.com'),
);

function firebaseProjectId(): string {
  const id = Deno.env.get('FIREBASE_PROJECT_ID')?.trim();
  if (id) return id;
  try {
    return String(JSON.parse(Deno.env.get('FIREBASE_SERVICE_ACCOUNT_JSON') ?? '{}').project_id ?? '');
  } catch {
    return '';
  }
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  try {
    const project = firebaseProjectId();
    if (!project) return reply(500, { error: 'FIREBASE_PROJECT_ID is not set' });

    const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!);
    const uid = await callerUid(req, db);
    if (!uid) return reply(401, { error: 'No device session' });

    const { id_token } = (await req.json()) as { id_token?: string };
    let phone: unknown;
    try {
      const { payload } = await jwtVerify(id_token ?? '', googleKeys, {
        issuer: `https://securetoken.google.com/${project}`,
        audience: project,
        algorithms: ['RS256'],
      });
      // A token from an old sign-in must not be reusable later.
      const age = Date.now() / 1000 - Number(payload.auth_time ?? 0);
      phone = age < 600 ? payload.phone_number : null;
    } catch (e) {
      console.warn('[verify-phone-login]', e);
    }
    // Logins are matched on the last ten digits, so only Indian numbers are unambiguous.
    if (typeof phone !== 'string' || !/^\+91\d{10}$/.test(phone)) return reply(401, { error: 'Phone not verified' });

    const { error } = await db.rpc('app_record_verified_phone', { p_uid: uid, p_phone: phone });
    if (error) throw error;
    return reply(200, { ok: true });
  } catch (e) {
    console.error('[verify-phone-login]', e);
    return reply(500, { error: 'Server error' });
  }
});
