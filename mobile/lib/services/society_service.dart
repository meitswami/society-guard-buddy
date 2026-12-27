import 'package:supabase_flutter/supabase_flutter.dart';

import '../core/config/env.dart';
import '../core/supabase/supabase_bootstrap.dart';

/// A society found on the login screen (web `LoginSociety`).
class LoginSociety {
  const LoginSociety({required this.id, required this.name, this.city});

  final String id;
  final String name;
  final String? city;

  factory LoginSociety.fromRow(Map<String, dynamic> r) => LoginSociety(
        id: r['id'] as String,
        name: (r['name'] as String?) ?? '',
        city: r['city'] as String?,
      );
}

/// Port of `src/lib/societiesLogin.ts`: what the login screen may know before anyone logged in.
class SocietyService {
  SupabaseClient get _db => SupabaseBootstrap.client;

  /// Societies for a login code, or for at least three letters of a name. The server returns five
  /// at most, so nobody can read the full list before logging in. Throws when the request fails.
  Future<List<LoginSociety>> findSociety(String query) async {
    if (!Env.isConfigured) return const [];
    final rows = await _db.rpc('app_find_society', params: {'p_query': query});
    return (rows as List).map((r) => LoginSociety.fromRow(Map<String, dynamic>.from(r as Map))).toList();
  }
}
