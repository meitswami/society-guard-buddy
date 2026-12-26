import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kutumbika_mobile/services/auth_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

SupabaseClient _client(Object? reply, void Function(http.Request) onRequest) => SupabaseClient(
      'http://localhost',
      'anon',
      authOptions: const AuthClientOptions(autoRefreshToken: false),
      httpClient: MockClient((request) async {
        onRequest(request);
        return http.Response(jsonEncode(reply), 200, headers: {'content-type': 'application/json'}, request: request);
      }),
    );

void main() {
  test('the password goes in the request body and the row comes back', () async {
    late http.Request sent;
    final db = _client({
      'status': 'ok',
      'row': {'id': '1', 'name': 'A'}
    }, (r) => sent = r);
    final result = await AuthService.callLogin(db, 'app_login_guard', {'p_password': 'p#1'});
    expect(result.status, 'ok');
    expect(result.row, {'id': '1', 'name': 'A'});
    expect(sent.url.path, '/rest/v1/rpc/app_login_guard');
    expect(sent.url.query, isEmpty);
    expect(jsonDecode(sent.body), {'p_password': 'p#1'});
  });

  test('wrong credentials have no row; a locked account throws', () async {
    final invalid = await AuthService.callLogin(_client({'status': 'invalid'}, (_) {}), 'app_login_admin', {});
    expect(invalid.row, isNull);
    await expectLater(
        AuthService.callLogin(_client({'status': 'locked'}, (_) {}), 'app_login_admin', {}), throwsA(isA<LoginLocked>()));
  });

  test('changePassword reports a wrong current password', () async {
    expect(await AuthService.changePassword(_client(false, (_) {}), 'admin', '1', 'a', 'b'), isFalse);
    expect(await AuthService.changePassword(_client(true, (_) {}), 'admin', '1', 'a', 'b'), isTrue);
  });
}
