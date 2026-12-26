import { supabase } from '@/integrations/supabase/client';

/**
 * Password checks run in the database (`app_*` functions, migration 20261226150000), so stored
 * passwords never reach the browser. See docs/architecture/LOGIN-SECURITY.md.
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

export type ResidentLoginRow = { id: string; name: string; phone: string; flat_id: string; flat_number: string };

export type SuperadminLoginRow = {
  id: string;
  name: string;
  username: string;
  recovery_email: string | null;
  totp_enabled: boolean;
  /** Only tells whether an authenticator is set up. The secret itself stays in the database. */
  totp_secret: string | null;
};

type LoginResult<Row, Extra extends string = never> =
  | { status: 'ok'; row: Row }
  | { status: Exclude<LoginStatus, 'ok'> | Extra; row?: undefined; message?: string };

async function callLogin<Row, Extra extends string = never>(
  fn: 'app_login_admin' | 'app_login_guard' | 'app_login_resident' | 'app_login_superadmin' | 'app_verify_superadmin_totp',
  args: Record<string, string | null>,
): Promise<LoginResult<Row, Extra>> {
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

/**
 * `new_household_member`: the flat's shared password is right, but this phone has no login yet.
 * Pass `flatId: null` to look the phone up in the whole society.
 */
export const loginResident = (societyId: string, flatId: string | null, phone: string, password: string) =>
  callLogin<ResidentLoginRow, 'new_household_member'>('app_login_resident', {
    p_society_id: societyId,
    p_flat_id: flatId,
    p_phone: phone,
    p_password: password,
  });

export const loginSuperadmin = (username: string, password: string) =>
  callLogin<SuperadminLoginRow>('app_login_superadmin', { p_username: username, p_password: password });

export const verifySuperadminTotp = async (id: string, code: string): Promise<LoginStatus> =>
  (await callLogin<null>('app_verify_superadmin_totp', { p_id: id, p_code: code })).status;

/** Translation key of the message for a login that did not succeed. */
export function loginErrorKey(status: string): string {
  if (status === 'locked') return 'login.tooManyAttempts';
  if (status === 'error') return 'login.connectionProblem';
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
