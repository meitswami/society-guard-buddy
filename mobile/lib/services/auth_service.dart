import 'package:supabase_flutter/supabase_flutter.dart';

import '../core/config/env.dart';
import '../core/supabase/device_session.dart';
import '../core/supabase/supabase_bootstrap.dart';
import '../models/admin_user.dart';
import '../models/guard_session.dart';
import 'admin_permissions.dart';

/// Too many wrong passwords for this account; the database refuses more for 15 minutes.
class LoginLocked implements Exception {
  const LoginLocked();
}

/// Answer of an `app_login_*` / `app_join_flat` / `app_verify_*` function.
class LoginReply {
  const LoginReply(this.status, {this.row, this.step, this.name});

  factory LoginReply.fromJson(Map<String, dynamic> json) {
    final row = json['row'];
    return LoginReply(
      '${json['status']}',
      row: row is Map ? Map<String, dynamic>.from(row) : null,
      step: json['step'] as String?,
      name: json['name'] as String?,
    );
  }

  /// `ok`, `invalid`, `not_verified`, `error`; residents also `other_flat`,
  /// `new_household_member`, `ask_admin` and `staff_no_app`; guards also `password_mode`.
  final String status;
  final Map<String, dynamic>? row;

  /// With `new_household_member`: what the phone must still tell before it can join the flat
  /// (`first_primary`, `claim_primary`, `new_member` or `no_primary`).
  final String? step;

  /// With `claim_primary`: the primary member's name.
  final String? name;
}

/// A flat that the phone verified by OTP is registered on (web `MyFlat`).
class MyFlat {
  const MyFlat({required this.flatId, required this.flatNumber, required this.societyId, required this.societyName});

  final String flatId;
  final String flatNumber;
  final String societyId;
  final String societyName;

  factory MyFlat.fromRow(Map<String, dynamic> r) => MyFlat(
        flatId: r['flat_id'] as String,
        flatNumber: (r['flat_number'] as String?) ?? '',
        societyId: r['society_id'] as String,
        societyName: (r['society_name'] as String?) ?? '',
      );
}

/// Translation key of the message for a login that did not succeed (web `loginErrorKey`).
String loginErrorKey(String status) => switch (status) {
      'locked' => 'login.tooManyAttempts',
      'error' || 'not_verified' => 'login.connectionProblem',
      'other_flat' => 'login.onboard.phoneOtherFlat',
      'ask_admin' => 'login.onboard.askAdmin',
      'staff_no_app' => 'login.onboard.staffNoAppBody',
      'password_mode' => 'login.guardOtpPasswordMode',
      _ => 'login.invalidCredentials',
    };

/// Logins, mirroring web `appLogin.ts`.
///
/// The database checks passwords, phones and fingerprint keys (`app_*` functions), so stored
/// passwords never reach the app, and remembers who this device now is. All logins throw
/// [LoginLocked] after too many attempts.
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

  static Future<LoginReply> callLogin(SupabaseClient db, String function, Map<String, dynamic> params) async {
    await DeviceSession.ensure(db);
    final reply = LoginReply.fromJson(Map<String, dynamic>.from(await db.rpc(function, params: params) as Map));
    if (reply.status == 'locked') throw const LoginLocked();
    return reply;
  }

  Future<LoginReply> _login(String function, Map<String, dynamic> params) async =>
      Env.isConfigured ? callLogin(_db, function, params) : const LoginReply('invalid');

  /// Admin (with its `society_roles`) for admin id + password in the society; null when wrong.
  Future<AdminUser?> findAdminForLogin({
    required String societyId,
    required String adminId,
    required String password,
  }) async {
    final reply = await _login('app_login_admin', {'p_society_id': societyId, 'p_admin_id': adminId, 'p_password': password});
    return reply.row == null ? null : adminFromRow(reply.row!);
  }

  /// Guard for guard id + password in the society; null when wrong.
  Future<GuardDbRow?> findGuardForLogin({
    required String societyId,
    required String guardId,
    required String password,
  }) async {
    final reply = await _login('app_login_guard', {'p_society_id': societyId, 'p_guard_id': guardId, 'p_password': password});
    return reply.row == null ? null : guardFromRow(reply.row!);
  }

  /// The flat number is typed: the answer is the same for a wrong password, phone or flat number.
  /// `new_household_member` means the flat's shared password is right but this phone has no login
  /// yet; continue with `ResidentLoginFinisher`.
  Future<LoginReply> loginResident({
    required String societyId,
    required String flatNumber,
    required String phone,
    required String password,
  }) =>
      _login('app_login_resident', {'p_society_id': societyId, 'p_flat_number': flatNumber, 'p_phone': phone, 'p_password': password});

  /// After [verifyPhoneOnServer]: logs in the guard who owns the phone that was just verified.
  Future<LoginReply> loginGuardByPhone(String societyId) => _login('app_login_phone', {'p_kind': 'guard', 'p_society_id': societyId});

  /// After [verifyPhoneOnServer]: logs in to one of the flats from [fetchMyFlats].
  Future<LoginReply> loginResidentByPhone(String flatId) => _login('app_login_phone', {'p_kind': 'resident', 'p_flat_id': flatId});

  /// After [verifyPhoneOnServer]: the flats that the phone is registered on, in any society.
  /// `status` is `ok`, `not_verified`, `ask_admin` (no flat) or `staff_no_app`.
  Future<({String status, List<MyFlat> flats})> fetchMyFlats() async {
    if (!Env.isConfigured) return (status: 'ask_admin', flats: const <MyFlat>[]);
    final reply = Map<String, dynamic>.from(await _db.rpc('app_my_flats') as Map);
    final flats = (reply['flats'] as List?) ?? const [];
    return (
      status: '${reply['status']}',
      flats: [for (final f in flats) MyFlat.fromRow(Map<String, dynamic>.from(f as Map))],
    );
  }

  /// Adds the phone that just logged in to the flat. [details] are the `p_*` answers of the step.
  Future<LoginReply> joinFlat(String step, Map<String, dynamic> details) => _login('app_join_flat', {'p_action': step, ...details});

  /// Fingerprint login with the key this device got when the fingerprint was registered.
  Future<LoginReply> loginWithDeviceKey(String kind, String key) => _login('app_login_device', {'p_kind': kind, 'p_key': key});

  /// Sends Firebase's signed proof that the SMS code was right to the server, which then trusts
  /// this device's phone number. Throws when the server does not accept it.
  static Future<void> verifyPhoneOnServer(String firebaseIdToken) async {
    if (!await DeviceSession.ensure()) throw StateError('no device session');
    await SupabaseBootstrap.client.functions.invoke('verify-phone-login', body: {'id_token': firebaseIdToken});
  }

  /// Registers a fingerprint of the logged-in person ([role], [userDbId]) and returns the secret
  /// key that stands for the login on this device. At most [maxPerUser] are kept, newest first.
  static Future<String> registerDevice(
    SupabaseClient db, {
    required String role,
    required String userDbId,
    required String credentialId,
    required String publicKey,
    required int maxPerUser,
  }) async {
    final table = db.from('biometric_credentials');
    final existing = await table
        .select('id, credential_id')
        .eq('user_type', role)
        .eq('user_id', userDbId)
        .order('created_at', ascending: true);
    final others = existing.where((c) => c['credential_id'] != credentialId).toList();
    final outdated = [
      ...existing.where((c) => c['credential_id'] == credentialId),
      if (others.length >= maxPerUser) ...others.take(others.length - maxPerUser + 1),
    ].map((c) => c['id'] as String).toList();
    if (outdated.isNotEmpty) await db.from('biometric_credentials').delete().inFilter('id', outdated);

    final saved = await db
        .from('biometric_credentials')
        .insert({'user_type': role, 'user_id': userDbId, 'credential_id': credentialId, 'public_key': publicKey})
        .select('id')
        .single();
    final key = await db.rpc('app_register_device', params: {'p_credential_id': saved['id']});
    if (key is String) return key;
    await db.from('biometric_credentials').delete().eq('id', saved['id'] as String);
    throw StateError('This device is not logged in on the server');
  }

  /// Checks a stored password (`kind`: `admin` or `resident`).
  static Future<bool> verifyPassword(SupabaseClient db, String kind, String id, String password) async =>
      await db.rpc('app_verify_password', params: {'p_kind': kind, 'p_id': id, 'p_password': password}) == true;

  /// False when the current password is wrong. A resident's applies to the whole flat.
  static Future<bool> changePassword(SupabaseClient db, String kind, String id, String current, String next) async =>
      await db.rpc('app_change_password',
          params: {'p_kind': kind, 'p_id': id, 'p_current': current, 'p_new': next}) ==
      true;

  /// Asks the society's admin to set a new password. The answer is the same whether or not the
  /// account exists.
  Future<void> requestPasswordReset({required String societyId, required String kind, required String identifier}) async {
    if (!Env.isConfigured) return;
    await _db.rpc('app_request_password_reset', params: {'p_society_id': societyId, 'p_kind': kind, 'p_identifier': identifier});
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

  Future<String?> fetchGuardDbId({
    required String societyId,
    required String guardId,
  }) async {
    if (!Env.isConfigured) return null;
    try {
      final row = await _db.from('guards').select('id').eq('guard_id', guardId).eq('society_id', societyId).maybeSingle();
      return row?['id'] as String?;
    } on PostgrestException {
      return null;
    }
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
