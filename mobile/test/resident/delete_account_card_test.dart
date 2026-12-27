import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kutumbika_mobile/core/i18n/i18n.dart';
import 'package:kutumbika_mobile/core/prefs/app_prefs.dart';
import 'package:kutumbika_mobile/core/theme/kutumbika_theme.dart';
import 'package:kutumbika_mobile/features/resident/widgets/delete_account_card.dart';
import 'package:kutumbika_mobile/models/resident_user.dart';
import 'package:kutumbika_mobile/models/session_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _session = SessionResident(
  societyId: 's1',
  societyName: 'Demo',
  resident: ResidentUser(id: 'r1', name: 'Asha', phone: '9999999999', flatId: 'f1', flatNumber: '101'),
);

Widget _host(Future<void> Function(SessionResident) send) => MaterialApp(
      theme: KutumbikaTheme.light(),
      builder: (context, child) => I18nScope(translator: const Translator(AppLang.en), child: child!),
      home: Scaffold(body: DeleteAccountCard(session: _session, sendRequest: send)),
    );

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({'app-lang': 'en'});
    await AppPrefs.init();
    await TranslationsStore.load();
  });

  testWidgets('sends one request, only after confirmation', (tester) async {
    final sent = <String>[];
    await tester.pumpWidget(_host((s) async => sent.add(s.resident.id)));

    await tester.tap(find.text('Request account deletion'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('No'));
    await tester.pumpAndSettle();
    expect(sent, isEmpty);

    await tester.tap(find.text('Request account deletion'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Send request'));
    await tester.pumpAndSettle();
    expect(sent, ['r1']);
    expect(find.textContaining('Request sent'), findsOneWidget);
    expect(find.text('Request account deletion'), findsNothing);
  });

  testWidgets('a failed request can be tried again', (tester) async {
    await tester.pumpWidget(_host((_) async => throw Exception('offline')));
    await tester.tap(find.text('Request account deletion'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Send request'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.textContaining('Could not send the request'), findsOneWidget);
    expect(find.text('Request account deletion'), findsOneWidget);
    await tester.pumpAndSettle(const Duration(seconds: 5));
  });

  testWidgets('explains what is deleted', (tester) async {
    await tester.pumpWidget(_host((_) async {}));
    await tester.tap(find.text('What is deleted and what is kept'));
    await tester.pumpAndSettle();
    expect(find.text('What data may be retained'), findsOneWidget);
  });
}
