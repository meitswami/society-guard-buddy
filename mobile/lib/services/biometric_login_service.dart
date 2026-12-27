import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:uuid/uuid.dart';

import '../core/supabase/db.dart';
import '../models/biometric_enrollment.dart';
import '../models/session_models.dart';
import 'auth_service.dart';
import 'biometric_service.dart';

class BiometricLoginFailure implements Exception {
  BiometricLoginFailure(this.message);
  final String message;
}

/// Quick login via device biometrics + secure storage (native counterpart to web WebAuthn).
class BiometricLoginService {
  static const maxEnrollmentsPerUser = 3;
  static const _indexKey = 'kutumbika_bio_login_index';

  final _storage = const FlutterSecureStorage();
  final _biometric = BiometricService();
  final _auth = AuthService();

  Future<List<BiometricEnrollment>> listEnrollments() async {
    if (kIsWeb) return const [];
    final raw = await _storage.read(key: _indexKey);
    if (raw == null || raw.isEmpty) return const [];

    final ids = (jsonDecode(raw) as List).cast<String>();
    final out = <BiometricEnrollment>[];
    for (final id in ids) {
      final row = await _storage.read(key: _enrollmentKey(id));
      if (row == null) continue;
      final enrollment = BiometricEnrollment.fromJson(jsonDecode(row) as Map<String, dynamic>);
      if (enrollment.deviceKey.isNotEmpty) out.add(enrollment);
    }
    return out;
  }

  Future<({String role, String userDbId, bool allowed})?> userContextFromSession(
    AppSessionState session,
  ) async {
    switch (session) {
      case SessionResident(:final resident):
        return (role: 'resident', userDbId: resident.id, allowed: true);
      case SessionGuard(:final societyId, :final guard):
        final dbId = await _auth.fetchGuardDbId(
          societyId: societyId,
          guardId: guard.guardId,
        );
        if (dbId == null) return null;
        return (role: 'guard', userDbId: dbId, allowed: true);
      case SessionAdmin(:final admin):
        return (
          role: 'admin',
          userDbId: admin.id,
          allowed: admin.permissions.biometric,
        );
      default:
        return null;
    }
  }

  Future<bool> hasEnrollment({
    required String role,
    required String userDbId,
  }) async {
    final all = await listEnrollments();
    return all.any((e) => e.role == role && e.userDbId == userDbId);
  }

  Future<int> enrollmentCount({
    required String role,
    required String userDbId,
  }) async {
    final all = await listEnrollments();
    return all.where((e) => e.role == role && e.userDbId == userDbId).length;
  }

  Future<void> enroll({
    required String role,
    required String userDbId,
    required String displayName,
    required String societyId,
    required String societyName,
    String? flatId,
    String? flatNumber,
    String? guardId,
  }) async {
    if (kIsWeb) throw BiometricLoginFailure('Biometric login is not available on web');

    final supported = await _biometric.isDeviceSupported();
    if (!supported) {
      throw BiometricLoginFailure('Biometrics not available on this device');
    }

    final ok = await _biometric.authenticate(
      reason: 'Confirm to enable fingerprint login',
      biometricOnly: false,
    );
    if (!ok) throw BiometricLoginFailure('Biometric confirmation cancelled');

    final existing = await listEnrollments();
    final forUser = existing.where((e) => e.role == role && e.userDbId == userDbId).toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));

    if (forUser.length >= maxEnrollmentsPerUser) {
      final toRemove = forUser.take(forUser.length - maxEnrollmentsPerUser + 1);
      for (final old in toRemove) {
        await removeEnrollment(old.id);
      }
    }

    final id = const Uuid().v4();
    final String deviceKey;
    try {
      deviceKey = await AuthService.registerDevice(
        db,
        role: role,
        userDbId: userDbId,
        credentialId: id,
        publicKey: 'native-local-auth:${defaultTargetPlatform.name}',
        maxPerUser: maxEnrollmentsPerUser,
      );
    } catch (e) {
      debugPrint('[biometric] register failed: $e');
      throw BiometricLoginFailure('Could not register this device. Check your connection and log in again.');
    }

    final enrollment = BiometricEnrollment(
      id: id,
      role: role,
      userDbId: userDbId,
      displayName: displayName,
      societyId: societyId,
      societyName: societyName,
      flatId: flatId,
      flatNumber: flatNumber,
      guardId: guardId,
      createdAt: DateTime.now(),
      deviceKey: deviceKey,
    );

    await _storage.write(
      key: _enrollmentKey(enrollment.id),
      value: jsonEncode(enrollment.toJson()),
    );

    final ids = (await listEnrollments()).map((e) => e.id).toList()..add(enrollment.id);
    await _storage.write(key: _indexKey, value: jsonEncode(ids));

    await _biometric.setEnabled(true);
  }

  Future<void> enrollFromSession(AppSessionState session) async {
    switch (session) {
      case SessionResident(:final societyId, :final societyName, :final resident):
        await enroll(
          role: 'resident',
          userDbId: resident.id,
          displayName: resident.name,
          societyId: societyId,
          societyName: societyName,
          flatId: resident.flatId,
          flatNumber: resident.flatNumber,
        );
      case SessionGuard(:final societyId, :final societyName, :final guard):
        final dbId = await _auth.fetchGuardDbId(
          societyId: societyId,
          guardId: guard.guardId,
        );
        if (dbId == null) throw BiometricLoginFailure('Guard record not found');
        await enroll(
          role: 'guard',
          userDbId: dbId,
          displayName: guard.name,
          societyId: societyId,
          societyName: societyName,
          guardId: guard.guardId,
        );
      case SessionAdmin(:final societyId, :final societyName, :final admin):
        if (!admin.permissions.biometric) {
          throw BiometricLoginFailure('Biometric not enabled for your admin role');
        }
        await enroll(
          role: 'admin',
          userDbId: admin.id,
          displayName: admin.name,
          societyId: societyId,
          societyName: societyName,
        );
      default:
        throw BiometricLoginFailure('Not logged in');
    }
  }

  Future<void> removeEnrollment(String enrollmentId) async {
    if (dbReady) {
      try {
        await db.from('biometric_credentials').delete().eq('credential_id', enrollmentId);
      } catch (e) {
        debugPrint('[biometric] server removal failed: $e');
      }
    }
    await _storage.delete(key: _enrollmentKey(enrollmentId));
    final all = await listEnrollments();
    final ids = all.where((e) => e.id != enrollmentId).map((e) => e.id).toList();
    if (ids.isEmpty) {
      await _storage.delete(key: _indexKey);
    } else {
      await _storage.write(key: _indexKey, value: jsonEncode(ids));
    }
  }

  Future<void> removeAllForUser({
    required String role,
    required String userDbId,
  }) async {
    final all = await listEnrollments();
    for (final e in all.where((e) => e.role == role && e.userDbId == userDbId)) {
      await removeEnrollment(e.id);
    }
  }

  String _enrollmentKey(String id) => 'kutumbika_bio_login_$id';
}
