import { supabase } from '@/integrations/supabase/client';
import { ensureDeviceSession } from '@/lib/deviceSession';

/**
 * Password checks run in the database (`app_*` functions, migration 20261226150000), so stored
 * passwords never reach the browser. A successful login also tells the database who this device
 * now is. See docs/architecture/LOGIN-SECURITY.md and TABLE-ACCESS.md.
 */

export type LoginStatus = 'ok' | 'invalid' | 'locked' | 'error';

export type AdminLoginRow = {
  id: string;
  admin_id: string;
  name: string;
  society_id: string | null;
  society_roles: { permissions: unknown; slug: string | null; role_name: string | null } | null;
};

export type GuardLoginRow = { id: string; guard_id: string; name: string; society_id: string | null };

export type ResidentLoginRow = {
  id: string;
  name: string;
  phone: string;
  flat_id: string;
  flat_number: string;
  society_id: string;
};

export type MyFlat = { flat_id: string; flat_number: string; society_id: string; society_name: string };

export type SuperadminLoginRow = {
  id: string;
  name: string;
  username: string;
  recovery_email: string | null;
  totp_enabled: boolean;
  /** Only tells whether an authenticator is set up. The secret itself stays in the database. */
  totp_secret: string | null;
};

/** What a phone without a login must still tell us before it can join a flat. */
export type JoinStep = 'first_primary' | 'claim_primary' | 'new_member' | 'no_primary';

type ResidentStatus = 'other_flat' | 'new_household_member' | 'ask_admin' | 'staff_no_app' | 'not_verified';

export type LoginResult<Row, Extra extends string = never> =
  | { status: 'ok'; row: Row }
  | { status: Exclude<LoginStatus, 'ok'> | Extra; row?: undefined; message?: string; step?: JoinStep; name?: string | null };

async function callLogin<Row, Extra extends string = never>(
  fn: `app_login_${string}` | 'app_verify_superadmin_totp' | 'app_join_flat',
  args: Record<string, string | null>,
): Promise<LoginResult<Row, Extra>> {
  await ensureDeviceSession();
  const { data, error } = await supabase.rpc(fn as never, args as never);
  if (error || !data) {
    console.error(`[${fn}]`, error);
    return { status: 'error', message: error?.message };
  }
  return data as LoginResult<Row, Extra>;
}

export const loginAdmin = (societyId: string, adminId: string, password: string) =>
  callLogin<AdminLoginRow>('app_login_admin', { p_society_id: societyId, p_admin_id: adminId, p_password: password });

export const loginGuard = (societyId: string, guardId: string, password: string) =>
  callLogin<GuardLoginRow>('app_login_guard', { p_society_id: societyId, p_guard_id: guardId, p_password: password });

export type ResidentLoginResult = LoginResult<ResidentLoginRow, ResidentStatus>;

/**
 * `new_household_member`: the flat's shared password is right, but this phone has no login there
 * yet; continue with finishResidentLogin. `other_flat`: right password, but for another flat. A flat
 * number that does not exist is `invalid`, like a wrong password.
 */
export const loginResident = (societyId: string, flatNumber: string, phone: string, password: string) =>
  callLogin<ResidentLoginRow, ResidentStatus>('app_login_resident', {
    p_society_id: societyId,
    p_flat_number: flatNumber,
    p_phone: phone,
    p_password: password,
  });

/** After `verifyPhoneOnServer`: logs in whoever owns the phone that was just verified. */
export const loginGuardByPhone = (societyId: string) =>
  callLogin<GuardLoginRow, 'password_mode' | 'not_verified'>('app_login_phone', { p_kind: 'guard', p_society_id: societyId });

export const loginResidentByPhone = (flatId: string) =>
  callLogin<ResidentLoginRow, ResidentStatus>('app_login_phone', { p_kind: 'resident', p_flat_id: flatId });

/** After `verifyPhoneOnServer`: the flats this phone is registered on, in any society. */
export async function fetchMyFlats(): Promise<{ status: string; flats: MyFlat[] }> {
  const { data, error } = await supabase.rpc('app_my_flats' as never);
  if (error || !data) {
    console.error('[app_my_flats]', error);
    return { status: 'error', flats: [] };
  }
  const reply = data as unknown as { status: string; flats?: MyFlat[] };
  return { status: reply.status, flats: reply.flats ?? [] };
}

export type JoinDetails = {
  p_name?: string;
  p_gender?: string;
  p_relation?: string;
  p_id_front?: string;
  p_id_back?: string;
  p_police?: string;
};

export const joinFlat = (step: JoinStep, details: JoinDetails = {}) =>
  callLogin<ResidentLoginRow, ResidentStatus>('app_join_flat', { p_action: step, ...details });

/** Fingerprint login with the key this device got when the fingerprint was registered. */
export const loginWithDeviceKey = <Row>(kind: 'admin' | 'guard' | 'resident' | 'superadmin', key: string) =>
  callLogin<Row>('app_login_device', { p_kind: kind, p_key: key });

/**
 * Sends Firebase's signed proof that the SMS code was right to the server, which then trusts this
 * device's phone number. Throws when the server does not accept it.
 */
export async function verifyPhoneOnServer(firebaseIdToken: string): Promise<void> {
  if (!(await ensureDeviceSession())) throw new Error('no device session');
  const { error } = await supabase.functions.invoke('verify-phone-login', { body: { id_token: firebaseIdToken } });
  if (error) throw error;
}

export const loginSuperadmin = (username: string, password: string) =>
  callLogin<SuperadminLoginRow>('app_login_superadmin', { p_username: username, p_password: password });

export const verifySuperadminTotp = async (id: string, code: string): Promise<LoginStatus> =>
  (await callLogin<null>('app_verify_superadmin_totp', { p_id: id, p_code: code })).status;

/** Translation key of the message for a login that did not succeed. */
export function loginErrorKey(status: string): string {
  if (status === 'locked') return 'login.tooManyAttempts';
  if (status === 'error' || status === 'not_verified') return 'login.connectionProblem';
  if (status === 'other_flat') return 'login.onboard.phoneOtherFlat';
  if (status === 'ask_admin') return 'login.onboard.askAdmin';
  if (status === 'staff_no_app') return 'login.onboard.staffNoAppBody';
  if (status === 'password_mode') return 'login.guardOtpPasswordMode';
  return 'login.invalidCredentials';
}

export async function verifyPassword(kind: 'admin' | 'resident', id: string, password: string): Promise<boolean> {
  const { data, error } = await supabase.rpc('app_verify_password' as never, {
    p_kind: kind,
    p_id: id,
    p_password: password,
  } as never);
  if (error) console.error('[app_verify_password]', error);
  return (data as unknown) === true;
}

/** False when the current password is wrong. A resident's new password applies to the whole flat. */
export async function changePassword(
  kind: 'admin' | 'resident',
  id: string,
  current: string,
  next: string,
): Promise<boolean> {
  const { data, error } = await supabase.rpc('app_change_password' as never, {
    p_kind: kind,
    p_id: id,
    p_current: current,
    p_new: next,
  } as never);
  if (error) console.error('[app_change_password]', error);
  return (data as unknown) === true;
}
