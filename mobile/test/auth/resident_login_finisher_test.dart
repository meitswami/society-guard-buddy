import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kutumbika_mobile/core/i18n/i18n.dart';
import 'package:kutumbika_mobile/core/prefs/app_prefs.dart';
import 'package:kutumbika_mobile/core/theme/kutumbika_theme.dart';
import 'package:kutumbika_mobile/features/auth/widgets/resident_otp_onboarding.dart';
import 'package:kutumbika_mobile/services/auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _row = {'id': 'r1', 'name': 'Asha', 'phone': '9876543210', 'flat_id': 'f1', 'flat_number': 'A-1', 'society_id': 's1', 'society_name': 'Green Park'};

class _Run {
  final joins = <(String, Map<String, dynamic>)>[];
  final errors = <String>[];
  ResidentLoginResult? result;
}

/// Opens a page with a button that finishes [reply]; the database answers [joined].
Future<_Run> _start(WidgetTester tester, LoginReply reply, {LoginReply joined = const LoginReply('ok', row: _row)}) async {
  final run = _Run();
  await tester.pumpWidget(MaterialApp(
    theme: KutumbikaTheme.light(),
    builder: (context, child) => I18nScope(translator: const Translator(AppLang.en), child: child!),
    home: Scaffold(
      body: Builder(
        builder: (context) => TextButton(
          onPressed: () async => run.result = await ResidentLoginFinisher.run(
            context,
            reply,
            joinFlat: (step, details) async {
              run.joins.add((step, details));
              return joined;
            },
            onError: run.errors.add,
          ),
          child: const Text('go'),
        ),
      ),
    ),
  ));
  await tester.tap(find.text('go'));
  await tester.pumpAndSettle();
  return run;
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({'app-lang': 'en'});
    await AppPrefs.init();
    await TranslationsStore.load();
  });

  testWidgets('a known resident goes straight in', (tester) async {
    final run = await _start(tester, const LoginReply('ok', row: _row));
    expect(run.result!.user.flatNumber, 'A-1');
    expect((run.result!.societyId, run.result!.societyName), ('s1', 'Green Park'));
    expect(run.result!.openFamilyTab, isFalse);
    expect(run.joins, isEmpty);
  });

  testWidgets('a refused login reports its message and asks nothing', (tester) async {
    final run = await _start(tester, const LoginReply('ask_admin'));
    expect(run.errors, ['login.onboard.askAdmin']);
    expect(run.joins, isEmpty);
  });

  testWidgets('first person of an empty flat gives a name and lands on the Family tab', (tester) async {
    final run = await _start(tester, const LoginReply('new_household_member', step: 'first_primary'));
    await tester.enterText(find.byType(TextField).first, 'Asha');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(run.joins.single.$1, 'first_primary');
    expect(run.joins.single.$2, {'p_name': 'Asha', 'p_gender': ''});
    expect(run.result!.openFamilyTab, isTrue);
  });

  testWidgets('saying yes to being the primary member claims it', (tester) async {
    final run = await _start(tester, const LoginReply('new_household_member', step: 'claim_primary', name: 'Asha'));
    expect(find.textContaining('Asha'), findsWidgets);
    await tester.tap(find.text('Yes'));
    await tester.pumpAndSettle();
    expect(run.joins.single.$1, 'claim_primary');
    expect(run.result, isNotNull);
  });

  testWidgets('saying no asks for a new member; cancelling joins nothing', (tester) async {
    final run = await _start(tester, const LoginReply('new_household_member', step: 'claim_primary', name: 'Asha'));
    await tester.tap(find.text('No'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(run.joins, isEmpty);
    expect(run.result, isNull);
    expect(run.errors, isEmpty);
  });

  testWidgets('a failed save is shown and does not log in', (tester) async {
    final run = await _start(tester, const LoginReply('new_household_member', step: 'claim_primary', name: 'A'), joined: const LoginReply('error'));
    await tester.tap(find.text('Yes'));
    await tester.pumpAndSettle();
    expect(run.result, isNull);
    expect(find.byType(Dialog).evaluate().isNotEmpty || find.byType(AlertDialog).evaluate().isNotEmpty, isTrue);
  });
}
