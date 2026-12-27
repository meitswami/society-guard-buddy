import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'db.dart';

/// The device's identity in the database (web `deviceSession.ts`). Every device signs in to
/// Supabase anonymously; the `app_login_*` functions then tie that identity to the person who
/// logged in, and the table rules go by it. See docs/architecture/TABLE-ACCESS.md.
abstract final class DeviceSession {
  static Future<bool>? _signingIn;

  /// False when no identity could be made. While the tables are open, password logins still work.
  static Future<bool> ensure([SupabaseClient? client]) =>
      _signingIn ??= _signIn(client ?? db).whenComplete(() => _signingIn = null);

  static Future<bool> _signIn(SupabaseClient client) async {
    if (client.auth.currentSession != null) return true;
    try {
      await client.auth.signInAnonymously();
      return true;
    } catch (e) {
      debugPrint('[device session] $e');
      return false;
    }
  }

  /// Forgets the login on the server. The device keeps its identity for the next one.
  static Future<void> end() async {
    if (!dbReady) return;
    try {
      await db.rpc('app_logout');
    } catch (e) {
      debugPrint('[app_logout] $e');
    }
  }
}
