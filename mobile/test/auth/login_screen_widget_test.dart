import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kutumbika_mobile/core/i18n/i18n.dart';
import 'package:kutumbika_mobile/core/prefs/app_prefs.dart';
import 'package:kutumbika_mobile/core/theme/kutumbika_theme.dart';
import 'package:kutumbika_mobile/features/auth/data/login_logic.dart';
import 'package:kutumbika_mobile/features/auth/login_screen.dart';
import 'package:kutumbika_mobile/features/auth/password_reset_screen.dart';
import 'package:kutumbika_mobile/features/auth/widgets/otp_login_flow.dart';
import 'package:kutumbika_mobile/features/auth/widgets/society_finder.dart';
import 'package:kutumbika_mobile/features/public/about_screen.dart';
import 'package:kutumbika_mobile/features/public/privacy_policy_screen.dart';
import 'package:kutumbika_mobile/features/public/society_signup_screen.dart';
import 'package:kutumbika_mobile/features/public/society_signup_status_screen.dart';
import 'package:kutumbika_mobile/services/login_remember.dart';
import 'package:kutumbika_mobile/services/society_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _host(Widget home, {AppLang lang = AppLang.en}) => ProviderScope(
      child: MaterialApp(
        theme: KutumbikaTheme.light(),
        builder: (context, child) => I18nScope(translator: Translator(lang), child: child!),
        home: home,
      ),
    );

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({'app-lang': 'en'});
    await AppPrefs.init();
    await TranslationsStore.load();
  });

  testWidgets('login starts with the OTP, lists no societies, and sells nothing', (tester) async {
    await tester.pumpWidget(_host(const LoginScreen()));
    await tester.pumpAndSettle();
    expect(find.text('Kutumbika'), findsOneWidget);
    // A resident with an OTP is asked for nothing but the phone.
    expect(find.byType(OtpLoginFlow), findsOneWidget);
    expect(find.byType(SocietyFinder), findsNothing);
    // Store rules: the paid society signup is offered on the website only.
    expect(find.text('Register a new society'), findsNothing);
    expect(find.textContaining('8,500'), findsNothing);
    expect(find.text('Privacy Policy'), findsOneWidget);
    expect(find.text('About'), findsOneWidget);
    // Superadmin entry is desktop-only (≥ 1024 wide); the default test surface is 800.
    expect(find.text('Platform superadmin login'), findsNothing);
  });

  testWidgets('password login asks for the society before the form', (tester) async {
    await tester.pumpWidget(_host(const LoginScreen()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ID & Password'));
    await tester.pumpAndSettle();
    expect(find.byType(SocietyFinder), findsOneWidget);
    expect(find.text('For example A-101'), findsNothing);
  });

  testWidgets('a remembered society shows the form with a typed flat number', (tester) async {
    SharedPreferences.setMockInitialValues({
      LoginRemember.storageKey: LoginRemember.encode(
        const LoginRememberData(societyId: 's', societyName: 'Green Park', role: 'resident', flatNumber: 'A-1'),
      ),
    });
    addTearDown(() => SharedPreferences.setMockInitialValues({'app-lang': 'en'}));
    await tester.pumpWidget(_host(const LoginScreen()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ID & Password'));
    await tester.pumpAndSettle();
    expect(find.text('Green Park'), findsOneWidget);
    expect(find.text('A-1'), findsOneWidget);
  });

  testWidgets('society finder searches from three letters, once per pause', (tester) async {
    final asked = <String>[];
    LoginSociety? chosen;
    await tester.pumpWidget(_host(Scaffold(
      body: SocietyFinder(
        value: null,
        onChanged: (s) => chosen = s,
        find: (q) async {
          asked.add(q);
          return q == 'none' ? const [] : const [LoginSociety(id: 's', name: 'Green Park', city: 'Jaipur')];
        },
      ),
    )));
    Future<void> type(String text) async {
      await tester.enterText(find.byType(TextField), text);
      await tester.pump(const Duration(milliseconds: 100));
    }

    await type('gr');
    await tester.pump(const Duration(seconds: 1));
    expect(asked, isEmpty);
    await type('gre');
    await type('green');
    await tester.pump(const Duration(seconds: 1));
    expect(asked, ['green']);
    await type('none');
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.textContaining('No society found'), findsOneWidget);
    await type('green');
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    await tester.tap(find.text('Green Park'));
    expect(chosen?.id, 's');
  });

  testWidgets('footer opens the privacy policy', (tester) async {
    await tester.pumpWidget(_host(const LoginScreen()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Privacy Policy'));
    await tester.pumpAndSettle();
    expect(find.text('1. Information we collect'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
  });

  testWidgets('phone width (360dp): login, signup, reset and legal pages lay out without overflow', (tester) async {
    _phoneSize(tester);
    await tester.pumpWidget(_host(const LoginScreen(), lang: AppLang.hi));
    await tester.pumpAndSettle();
    await tester.pumpWidget(_host(const SocietySignupScreen(), lang: AppLang.hi));
    await tester.pumpAndSettle();
    await tester.pumpWidget(_host(const SocietySignupScreen()));
    await tester.pumpAndSettle();
    await tester.pumpWidget(_host(const PasswordResetScreen(userType: ResetUserType.guard, societyId: 's')));
    await tester.pumpAndSettle();
    expect(find.text('Guard ID / Phone'), findsOneWidget);
    await tester.pumpWidget(_host(const AboutScreen(), lang: AppLang.hi));
    await tester.pumpAndSettle();
    await tester.pumpWidget(_host(const SocietySignupStatusScreen()));
    await tester.pumpAndSettle();
    expect(find.text('FAILED'), findsOneWidget);
  });

  testWidgets('public pages render in Hindi', (tester) async {
    await tester.pumpWidget(_host(const AboutScreen(), lang: AppLang.hi));
    await tester.pumpAndSettle();
    expect(find.text('हमारी दृष्टि'), findsOneWidget);
    await tester.pumpWidget(_host(const PrivacyPolicyScreen(), lang: AppLang.hi));
    await tester.pumpAndSettle();
    expect(find.text('गोपनीयता नीति'), findsOneWidget);
    await tester.pumpWidget(_host(const SocietySignupScreen(), lang: AppLang.hi));
    await tester.pumpAndSettle();
    expect(find.text('अपनी सोसाइटी बनाएं'), findsOneWidget);
  });
}

void _phoneSize(WidgetTester tester) {
  tester.view.physicalSize = const Size(360 * 3, 740 * 3);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
}
