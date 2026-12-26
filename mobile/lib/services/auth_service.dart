import 'package:supabase_flutter/supabase_flutter.dart';

import '../core/config/env.dart';
import '../core/supabase/supabase_bootstrap.dart';
import '../models/admin_user.dart';
import '../models/guard_session.dart';
import '../models/resident_user.dart';
import '../utils/phone_utils.dart';
import 'admin_permissions.dart';

class AuthFailure implements Exception {
  AuthFailure(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Too many wrong passwords for this account; the database refuses more for 15 minutes.
class LoginLocked implements Exception {
  const LoginLocked();
}

/// Password-based login mirroring web `UnifiedLoginPage.handleCredentialLogin`.
///
/// Passwords are checked in the database (`app_login_*` functions), so stored ones never
/// reach the app. The `find*` methods return null for wrong credentials and throw
/// [LoginLocked] after too many attempts; the older `login*` methods throw [AuthFailure]
/// for wrong credentials and are kept for existing callers.
class AuthService {
  SupabaseClient get _db => SupabaseBootstrap.client;

  static AdminUser adminFromRow(Map<String, dynamic> map) => AdminUser(
        id: map['id'] as String,
        name: (map['name'] as String?) ?? '',
        adminId: map['admin_id'] as String,
        societyId: map['society_id'] as String?,
        permissions: AdminPanelPermissions.fromAdminJoin(map),
      );

  static GuardDbRow guardFromRow(Map<String, dynamic> map) => GuardDbRow(
        dbId: map['id'] as String,
        societyId: map['society_id'] as String?,
        session: GuardSession(
          guardId: map['guard_id'] as String,
          name: (map['name'] as String?) ?? '',
        ),
      );

  /// Web `maybeSingle()` semantics: a PostgREST error (e.g. several rows) yields no data.
  /// Network errors still propagate so the UI can report a connection problem.
  static Future<Map<String, dynamic>?> _maybeRow(Future<Map<String, dynamic>?> query) async {
    try {
      final row = await query;
      return row == null ? null : Map<String, dynamic>.from(row);
    } on PostgrestException {
      return null;
    }
  }

  /// Runs an `app_login_*` / `app_verify_*` function and returns `{status, row}`.
  static Future<({String status, Map<String, dynamic>? row})> callLogin(
      SupabaseClient db, String function, Map<String, dynamic> params) async {
    final data = Map<String, dynamic>.from(await db.rpc(function, params: params) as Map);
    final status = '${data['status']}';
    if (status == 'locked') throw const LoginLocked();
    final row = data['row'];
    return (status: status, row: row is Map ? Map<String, dynamic>.from(row) : null);
  }

  // ---------------------------------------------------------------------------
  // Unified login queries (web parity)
  // ---------------------------------------------------------------------------

  /// Admin (with its `society_roles`) for admin id + password in the society.
  Future<AdminUser?> findAdminForLogin({
    required String societyId,
    required String adminId,
    required String password,
  }) async {
    if (!Env.isConfigured) return null;
    final (status: _, :row) = await callLogin(
        _db, 'app_login_admin', {'p_society_id': societyId, 'p_admin_id': adminId, 'p_password': password});
    return row == null ? null : adminFromRow(row);
  }

  /// Guard for guard id + password in the society.
  Future<GuardDbRow?> findGuardForLogin({
    required String societyId,
    required String guardId,
    required String password,
  }) async {
    if (!Env.isConfigured) return null;
    final (status: _, :row) = await callLogin(
        _db, 'app_login_guard', {'p_society_id': societyId, 'p_guard_id': guardId, 'p_password': password});
    return row == null ? null : guardFromRow(row);
  }

  /// Login for phone + password on the chosen flat. `newHouseholdMember` is true when the
  /// flat's shared password is right but this phone has no login there yet.
  Future<({ResidentUser? resident, bool newHouseholdMember})> findResidentForPassword({
    required String societyId,
    required String flatId,
    required String phone,
    required String password,
  }) async {
    if (!Env.isConfigured) return (resident: null, newHouseholdMember: false);
    final (:status, :row) = await callLogin(_db, 'app_login_resident',
        {'p_society_id': societyId, 'p_flat_id': flatId, 'p_phone': phone, 'p_password': password});
    return (
      resident: row == null ? null : ResidentUser.fromRow(row),
      newHouseholdMember: status == 'new_household_member',
    );
  }

  /// Checks a stored password (`kind`: `admin` or `resident`).
  static Future<bool> verifyPassword(SupabaseClient db, String kind, String id, String password) async =>
      await db.rpc('app_verify_password', params: {'p_kind': kind, 'p_id': id, 'p_password': password}) == true;

  /// False when the current password is wrong. A resident's applies to the whole flat.
  static Future<bool> changePassword(SupabaseClient db, String kind, String id, String current, String next) async =>
      await db.rpc('app_change_password',
          params: {'p_kind': kind, 'p_id': id, 'p_current': current, 'p_new': next}) ==
      true;

  /// `flats.flat_number` for a flat id ('' when unknown).
  Future<String> fetchFlatNumber(String flatId) async {
    if (!Env.isConfigured) return '';
    final row = await _maybeRow(_db.from('flats').select('flat_number').eq('id', flatId).maybeSingle());
    return (row?['flat_number'] as String?) ?? '';
  }

  // ---------------------------------------------------------------------------
  // Older throwing API (kept for existing callers)
  // ---------------------------------------------------------------------------

  Future<ResidentUser> loginResident({
    required String societyId,
    required String flatId,
    required String identifier,
    required String password,
  }) async {
    if (!Env.isConfigured) {
      throw AuthFailure('Supabase not configured');
    }

    final id = normalizeLoginPhone(identifier);
    final (:resident, newHouseholdMember: _) =
        await findResidentForPassword(societyId: societyId, flatId: flatId, phone: id, password: password);
    if (resident != null) return resident;
    throw AuthFailure('Invalid phone or password');
  }

  Future<GuardSession> loginGuard({
    required String societyId,
    required String guardId,
    required String password,
  }) async {
    if (!Env.isConfigured) throw AuthFailure('Supabase not configured');
    final row = await findGuardForLogin(societyId: societyId, guardId: guardId, password: password);
    if (row == null) throw AuthFailure('Invalid guard ID or password');
    return row.session;
  }

  Future<AdminUser> loginAdmin({
    required String societyId,
    required String adminId,
    required String password,
  }) async {
    if (!Env.isConfigured) throw AuthFailure('Supabase not configured');
    final admin = await findAdminForLogin(societyId: societyId, adminId: adminId, password: password);
    if (admin == null) throw AuthFailure('Invalid admin ID or password');
    return admin;
  }

  Future<bool> validateResidentId(String residentId) async {
    if (!Env.isConfigured) return false;
    final row = await _db.from('resident_users').select('id').eq('id', residentId).maybeSingle();
    return row != null;
  }

  Future<bool> validateAdminId(String adminId) async {
    if (!Env.isConfigured) return false;
    final row = await _db.from('admins').select('id').eq('id', adminId).maybeSingle();
    return row != null;
  }

  Future<ResidentUser?> fetchResidentById(String id) async {
    if (!Env.isConfigured) return null;
    final row = await _maybeRow(_db.from('resident_users').select('*').eq('id', id).maybeSingle());
    if (row == null) return null;
    return ResidentUser.fromRow(row);
  }

  Future<String?> fetchFlatSocietyId(String flatId) async {
    if (!Env.isConfigured) return null;
    final row = await _maybeRow(_db.from('flats').select('society_id').eq('id', flatId).maybeSingle());
    return row?['society_id'] as String?;
  }

  Future<GuardDbRow?> fetchGuardByDbId(String dbId) async {
    if (!Env.isConfigured) return null;
    final row = await _maybeRow(_db.from('guards').select('*').eq('id', dbId).maybeSingle());
    if (row == null) return null;
    return guardFromRow(row);
  }

  Future<String?> fetchGuardDbId({
    required String societyId,
    required String guardId,
  }) async {
    if (!Env.isConfigured) return null;
    final row = await _maybeRow(_db.from('guards').select('id').eq('guard_id', guardId).eq('society_id', societyId).maybeSingle());
    return row?['id'] as String?;
  }

  Future<AdminUser?> fetchAdminById(String id) async {
    if (!Env.isConfigured) return null;
    final row = await _maybeRow(_db.from('admins').select('*, society_roles(permissions, slug, role_name)').eq('id', id).maybeSingle());
    if (row == null) return null;
    return adminFromRow(row);
  }
}

class GuardDbRow {
  const GuardDbRow({
    required this.dbId,
    required this.societyId,
    required this.session,
  });

  final String dbId;
  final String? societyId;
  final GuardSession session;
}
