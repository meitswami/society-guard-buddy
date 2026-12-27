import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Remembers last login society / role / flat number / mobile for autofill (fields stay editable).
/// Port of web `src/lib/loginRemember.ts` — same storage key and JSON shape (`v: 1`).
class LoginRemember {
  LoginRemember._();

  static const storageKey = 'sgb_login_remember_v1';

  /// Web `sessionStorage['sgb_open_family_tab']` — set after first-time onboarding so the
  /// resident area opens the Family tab once.
  static const openFamilyTabKey = 'sgb_open_family_tab';

  static const validRoles = {'guard', 'admin', 'resident'};

  /// Web `normalizePhone`: last 10 digits when there are at least 10, otherwise all digits
  /// (null when there are none).
  static String? normalizePhone(String? phone) {
    if (phone == null || phone.isEmpty) return null;
    final all = phone.replaceAll(RegExp(r'\D'), '');
    final last10 = all.length > 10 ? all.substring(all.length - 10) : all;
    if (last10.length >= 10) return last10;
    return all.isEmpty ? null : all;
  }

  /// Parses the stored JSON (null for missing / corrupt / other versions).
  static LoginRememberData? decode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final map = jsonDecode(raw);
      if (map is! Map || map['v'] != 1) return null;
      String? s(Object? v) => v is String ? v : null;
      return LoginRememberData(
        societyId: s(map['societyId']),
        societyName: s(map['societyName']),
        role: s(map['role']),
        flatNumber: s(map['flatNumber']),
        phone: s(map['phone']),
      );
    } catch (_) {
      return null;
    }
  }

  static String encode(LoginRememberData data) => jsonEncode(data.toJson());

  /// Web `writeLoginRemember(patch)` merge rules. A key present in [patch] overwrites the
  /// stored value (blank / null clears it); keys not present keep the previous value.
  static LoginRememberData merge(LoginRememberData? prev, Map<String, String?> patch) {
    String? blankToNull(String? v) {
      final t = v?.trim() ?? '';
      return t.isEmpty ? null : t;
    }

    var next = prev ?? const LoginRememberData();
    if (patch.containsKey('societyId')) {
      next = next.copyWith(societyId: () => blankToNull(patch['societyId']));
    }
    if (patch.containsKey('societyName')) {
      next = next.copyWith(societyName: () => blankToNull(patch['societyName']));
    }
    if (patch.containsKey('role')) {
      final r = patch['role'];
      next = next.copyWith(role: () => (r == null || r.isEmpty) ? null : r);
    }
    if (patch.containsKey('flatNumber')) {
      next = next.copyWith(flatNumber: () => blankToNull(patch['flatNumber']));
    }
    if (patch.containsKey('phone')) {
      next = next.copyWith(phone: () => normalizePhone(patch['phone']));
    }
    return next;
  }

  static Future<LoginRememberData?> read() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return decode(prefs.getString(storageKey));
    } catch (_) {
      return null;
    }
  }

  /// Merge-patch remembered login fields (see [merge]). Keys: `societyId`, `societyName`, `role`, `flatNumber`, `phone`.
  static Future<void> patch(Map<String, String?> patch) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final next = merge(decode(prefs.getString(storageKey)), patch);
      await prefs.setString(storageKey, encode(next));
    } catch (_) {
      // Storage unavailable — autofill is best effort, like web quota / private mode.
    }
  }

  /// Flag the resident area to open the Family tab once (web `sgb_open_family_tab`).
  static Future<void> setOpenFamilyTab() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(openFamilyTabKey, '1');
    } catch (_) {}
  }

  /// Reads and clears the Family-tab flag (resident shell calls this once after login).
  static Future<bool> consumeOpenFamilyTab() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final on = prefs.getString(openFamilyTabKey) == '1';
      if (on) await prefs.remove(openFamilyTabKey);
      return on;
    } catch (_) {
      return false;
    }
  }
}

class LoginRememberData {
  const LoginRememberData({
    this.societyId,
    this.societyName,
    this.role,
    this.flatNumber,
    this.phone,
  });

  final String? societyId;
  final String? societyName;
  final String? role;
  final String? flatNumber;
  final String? phone;

  /// Role only when it is one of `guard` / `admin` / `resident` (web restore check).
  String? get validRole => LoginRemember.validRoles.contains(role) ? role : null;

  LoginRememberData copyWith({
    String? Function()? societyId,
    String? Function()? societyName,
    String? Function()? role,
    String? Function()? flatNumber,
    String? Function()? phone,
  }) =>
      LoginRememberData(
        societyId: societyId == null ? this.societyId : societyId(),
        societyName: societyName == null ? this.societyName : societyName(),
        role: role == null ? this.role : role(),
        flatNumber: flatNumber == null ? this.flatNumber : flatNumber(),
        phone: phone == null ? this.phone : phone(),
      );

  Map<String, Object?> toJson() => {
        'v': 1,
        if (societyId != null) 'societyId': societyId,
        if (societyName != null) 'societyName': societyName,
        if (role != null) 'role': role,
        if (flatNumber != null) 'flatNumber': flatNumber,
        if (phone != null) 'phone': phone,
      };

  @override
  bool operator ==(Object other) =>
      other is LoginRememberData &&
      other.societyId == societyId &&
      other.societyName == societyName &&
      other.role == role &&
      other.flatNumber == flatNumber &&
      other.phone == phone;

  @override
  int get hashCode => Object.hash(societyId, societyName, role, flatNumber, phone);

  @override
  String toString() => 'LoginRememberData(societyId: $societyId, societyName: $societyName, role: $role, flatNumber: $flatNumber, phone: $phone)';
}
