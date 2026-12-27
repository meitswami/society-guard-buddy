import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/env.dart';
import '../../core/supabase/device_session.dart';
import '../../core/ui/ui.dart';
import '../../models/biometric_enrollment.dart';
import '../../models/resident_user.dart';
import '../../models/session_models.dart';
import '../../providers/session_provider.dart';
import '../../services/auth_service.dart';
import '../../services/biometric_login_service.dart';
import '../../services/biometric_service.dart';
import '../../services/guard_session_service.dart';
import '../../services/login_remember.dart';
import '../../services/society_service.dart';
import '../public/data/society_signup_service.dart';
import '../public/public_nav.dart';
import '../superadmin/superadmin_login_view.dart';
import 'data/auth_audit.dart';
import 'data/login_geofence.dart';
import 'data/login_logic.dart';
import 'password_reset_screen.dart';
import 'widgets/guard_login_preview.dart';
import 'widgets/login_footer.dart';
import 'widgets/login_widgets.dart';
import 'widgets/otp_login_flow.dart';
import 'widgets/resident_otp_onboarding.dart';
import 'widgets/society_finder.dart';

/// Unified login — port of web `UnifiedLoginPage`: role → OTP (resident / guard) or ID & password.
/// After the OTP a resident chooses among their own flats. Guards, admins and residents with a
/// password find their society by name or code, and type the flat number: nothing is listed
/// before login. Also fingerprint quick login, guard preview, password reset, "Register a new
/// society", legal footer, language / theme toggles.
class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key});

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  final _societyService = SocietyService();
  final _auth = AuthService();
  final _guardSessions = GuardSessionService();

  final _identifier = TextEditingController();
  final _password = TextEditingController();
  final _flatNumber = TextEditingController();

  LoginSociety? _society;
  LoginRole _role = LoginRole.resident;

  /// The flats of the phone that was just verified, when there is more than one.
  List<MyFlat> _myFlats = const [];
  bool _superadminMode = false;
  LoginMode _loginMode = LoginMode.otp;
  bool _showPassword = false;
  String _error = '';
  bool _loading = false;
  bool _bioAvailable = false;
  bool _bioLoading = false;
  String _rememberedPhone = '';
  PendingSocietySignup? _pendingSignup;

  @override
  void initState() {
    super.initState();
    unawaited(_restoreRemembered());
    BiometricService().isDeviceSupported().then((v) {
      if (mounted) setState(() => _bioAvailable = v);
    });
    SocietySignupStore.readPending().then((p) {
      if (mounted) setState(() => _pendingSignup = p);
    });
  }

  @override
  void dispose() {
    _identifier.dispose();
    _password.dispose();
    _flatNumber.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // Remembered society / role / flat number / phone (web `readLoginRemember`)
  // ---------------------------------------------------------------------------

  Future<void> _restoreRemembered() async {
    final rem = await LoginRemember.read();
    if (rem == null || !mounted) return;
    setState(() {
      final id = rem.societyId;
      final name = rem.societyName;
      if (id != null && name != null) _society = LoginSociety(id: id, name: name);
      _role = loginRoleFromKey(rem.validRole) ?? LoginRole.resident;
      if (_role == LoginRole.admin) _loginMode = LoginMode.credentials;
      _flatNumber.text = rem.flatNumber ?? '';
      _rememberedPhone = rem.phone ?? '';
      if (_role == LoginRole.resident) _identifier.text = _rememberedPhone;
    });
  }

  void _persist(Map<String, String?> patch) => unawaited(LoginRemember.patch(patch));

  // ---------------------------------------------------------------------------
  // Selections
  // ---------------------------------------------------------------------------

  void _onSociety(LoginSociety? next) {
    setState(() {
      _society = next;
      _flatNumber.clear();
      _error = '';
    });
    _persist({'societyId': next?.id, 'societyName': next?.name, 'flatNumber': null});
  }

  void _onRole(LoginRole? next) {
    if (next == null) return;
    setState(() {
      _role = next;
      _loginMode = next == LoginRole.admin ? LoginMode.credentials : LoginMode.otp;
      _identifier.text = next == LoginRole.resident ? _rememberedPhone : '';
      _password.clear();
      _myFlats = const [];
      _error = '';
    });
    _persist({'role': next.name});
  }

  void _onOtpPhoneChange(String phone) {
    _rememberedPhone = phone;
    _persist({'role': _role.name, 'phone': phone});
  }

  void _onIdentifierChanged(String next) {
    if (_role != LoginRole.resident) return;
    final digits = phoneInputDigits(next);
    _rememberedPhone = digits;
    _persist({'role': 'resident', 'phone': digits});
  }

  void _fail(String message) {
    if (mounted) setState(() => _error = message);
  }

  /// Error from a web translation key (safe after async gaps).
  void _failKey(String key) {
    if (!mounted) return;
    setState(() => _error = context.t(key));
  }

  Future<bool> _withinFence(String societyId) async {
    final result = await checkSocietyGeofence(societyId, GeofencePolicy.permissive);
    // The guard was already logged in on the server to read the allowed area.
    if (!result.ok) await DeviceSession.end();
    return result.ok;
  }

  // ---------------------------------------------------------------------------
  // Session hand-off (router redirects on session change)
  // ---------------------------------------------------------------------------

  Future<void> _enterResident(ResidentUser resident, {required String societyId, required String societyName}) async {
    _persist({
      'societyId': societyId,
      'societyName': societyName,
      'role': 'resident',
      'flatNumber': resident.flatNumber,
      'phone': resident.phone,
    });
    try {
      await ref.read(sessionProvider.notifier).loginResident(societyId: societyId, societyName: societyName, resident: resident);
    } catch (_) {}
  }

  /// Opens the shift of a guard whom the server accepted; an error is shown when it may not start.
  Future<void> _enterGuard(GuardDbRow guard, LoginSociety society, {String method = 'password', String? phone}) async {
    if (!await _withinFence(society.id)) return _failKey('admin.geofenceBlocked');
    final session = guard.session;
    final shiftId = await _guardSessions.establishGuardSession(societyId: society.id, guard: session);
    if (!mounted) return;
    if (shiftId == null) return _failKey('login.invalidCredentials');
    if (method == 'fingerprint') {
      AuthAudit.biometricLogin('guard', guard.dbId, session.name, societyId: society.id);
    } else {
      AuthAudit.loginSuccess('guard', session.guardId, session.name, method: method, societyId: society.id);
    }
    _persist({
      'societyId': society.id,
      'societyName': society.name,
      'role': 'guard',
      if (phone != null) 'phone': phone,
    });
    try {
      await ref
          .read(sessionProvider.notifier)
          .loginGuard(societyId: society.id, societyName: society.name, guard: session, shiftId: shiftId);
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // OTP verified (web `handleOtpVerified`)
  // ---------------------------------------------------------------------------

  Future<void> _handleOtpVerified(String phone) async {
    _fail('');
    try {
      if (_role == LoginRole.guard) {
        final society = _society;
        if (society == null) return _failKey('login.pickSocietyFirst');
        final reply = await _auth.loginGuardByPhone(society.id);
        if (!mounted) return;
        final row = reply.row;
        if (row == null) {
          return _failKey(reply.status == 'invalid' ? 'login.guardOtpPhoneNotRegistered' : loginErrorKey(reply.status));
        }
        await _enterGuard(AuthService.guardFromRow(row), society, method: 'otp', phone: normalizeLoginPhone(phone));
        return;
      }

      final mine = await _auth.fetchMyFlats();
      if (!mounted) return;
      if (mine.status != 'ok') {
        return _failKey(mine.status == 'ask_admin' ? 'login.phoneNotRegistered' : loginErrorKey(mine.status));
      }
      if (mine.flats.length == 1) return await _enterMyFlat(mine.flats.single);
      setState(() => _myFlats = mine.flats);
    } on LoginLocked {
      _failKey('login.tooManyAttempts');
    } catch (_) {
      _failKey('login.connectionProblem');
    }
  }

  Future<void> _enterMyFlat(MyFlat flat) async {
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      await _finishResident(await _auth.loginResidentByPhone(flat.flatId), method: 'otp');
    } on LoginLocked {
      _failKey('login.tooManyAttempts');
    } catch (_) {
      _failKey('login.connectionProblem');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _finishResident(LoginReply reply, {required String method}) async {
    if (!mounted) return;
    final result = await ResidentLoginFinisher.run(context, reply, joinFlat: _auth.joinFlat, onError: _failKey);
    if (result == null || !mounted) return;
    if (result.openFamilyTab) await LoginRemember.setOpenFamilyTab();
    final user = result.user;
    AuthAudit.loginSuccess('resident', user.id, user.name, method: method, societyId: result.societyId);
    await _enterResident(user, societyId: result.societyId, societyName: result.societyName);
  }

  // ---------------------------------------------------------------------------
  // ID & password (web `handleCredentialLogin`)
  // ---------------------------------------------------------------------------

  Future<void> _handleCredentialLogin() async {
    FocusScope.of(context).unfocus();
    setState(() => _error = '');
    final society = _society;
    if (society == null) return _failKey('login.pickSocietyFirst');
    final role = _role;
    final flatNumber = _flatNumber.text.trim();
    if (role == LoginRole.resident && flatNumber.isEmpty) return _failKey('login.pickFlatFirst');
    final password = _password.text;
    if (_identifier.text.isEmpty || password.isEmpty) return _failKey('login.enterBoth');

    setState(() => _loading = true);
    final idRaw = _identifier.text.trim();
    final id = credentialIdentifier(role, idRaw);
    try {
      switch (role) {
        case LoginRole.admin:
          final admin = await _auth.findAdminForLogin(societyId: society.id, adminId: idRaw, password: password);
          if (!mounted) return;
          if (admin == null) {
            AuthAudit.loginFailed('admin', idRaw, societyId: society.id);
            return _failKey('login.invalidCredentials');
          }
          AuthAudit.loginSuccess('admin', admin.id, admin.name, societyId: society.id);
          try {
            await ref.read(sessionProvider.notifier).loginAdmin(
                  societyId: admin.societyId ?? society.id,
                  societyName: society.name,
                  admin: admin,
                );
          } catch (_) {}
          return;

        case LoginRole.guard:
          final guard = await _auth.findGuardForLogin(societyId: society.id, guardId: idRaw, password: password);
          if (!mounted) return;
          if (guard == null) {
            AuthAudit.loginFailed('guard', idRaw, societyId: society.id);
            return _failKey('login.invalidCredentials');
          }
          await _enterGuard(guard, society);
          return;

        case LoginRole.resident:
          final reply = await _auth.loginResident(societyId: society.id, flatNumber: flatNumber, phone: id, password: password);
          if (reply.status == 'invalid') AuthAudit.loginFailed('resident', idRaw, societyId: society.id);
          await _finishResident(reply, method: 'password');
          return;
      }
    } on LoginLocked {
      if (mounted) _failKey('login.tooManyAttempts');
    } catch (_) {
      _failKey('login.connectionProblem');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  // ---------------------------------------------------------------------------
  // Fingerprint (web `handleUnifiedBiometricLogin`; native enrollments instead of passkeys)
  // ---------------------------------------------------------------------------

  Future<BiometricEnrollment?> _pickEnrollment(List<BiometricEnrollment> options) async {
    if (options.length == 1) return options.first;
    return showModalBottomSheet<BiometricEnrollment>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Text(ctx.tr('Choose account', 'खाता चुनें'), style: AppText.sectionTitle(ctx)),
            ),
            for (final e in options)
              ListTile(
                leading: Icon(Icons.fingerprint, color: ctx.tokens.primary),
                title: Text(e.displayName),
                subtitle: Text([e.guardId, e.flatNumber, e.societyName].whereType<String>().where((s) => s.isNotEmpty).join(' · ')),
                onTap: () => Navigator.pop(ctx, e),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _handleBiometricLogin() async {
    setState(() => _error = '');
    final role = _role;

    setState(() => _bioLoading = true);
    try {
      final roleKey = role.name;
      final all = (await BiometricLoginService().listEnrollments()).where((e) => e.role == roleKey).toList()
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
      if (!mounted) return;
      if (all.isEmpty) return _failKey('biometric.notRegistered');
      final picked = await _pickEnrollment(all);
      if (picked == null || !mounted) return;

      final ok = await BiometricService().authenticate(reason: context.t('biometric.loginButton'), biometricOnly: false);
      if (!mounted) return;
      if (!ok) return _fail(context.tr('Fingerprint sign-in cancelled', 'फ़िंगरप्रिंट प्रवेश रद्द किया गया'));

      final reply = await _auth.loginWithDeviceKey(roleKey, picked.deviceKey);
      if (!mounted) return;
      final row = reply.row;
      if (row == null) {
        // The password changed, or the device was removed from the list: register it again.
        await BiometricLoginService().removeEnrollment(picked.id);
        return _failKey('biometric.notRegistered');
      }

      final societyId = (row['society_id'] as String?) ?? picked.societyId;
      final societyName = (row['society_name'] as String?) ?? picked.societyName;
      if (role == LoginRole.guard) {
        await _enterGuard(AuthService.guardFromRow(row), LoginSociety(id: societyId, name: societyName), method: 'fingerprint');
        return;
      }
      final resident = ResidentUser.fromRow(row);
      AuthAudit.biometricLogin('resident', resident.id, resident.name, societyId: societyId);
      await _enterResident(resident, societyId: societyId, societyName: societyName);
    } catch (_) {
      _failKey('login.connectionProblem');
    } finally {
      if (mounted) setState(() => _bioLoading = false);
    }
  }

  // ---------------------------------------------------------------------------
  // Superadmin (web `superadminMode` + `SuperadminLoginForm variant="embedded"`)
  // ---------------------------------------------------------------------------

  void _exitSuperadmin() {
    setState(() {
      _superadminMode = false;
      _error = '';
      _identifier.clear();
      _password.clear();
    });
  }

  void _onSuperadminLoggedIn(SessionSuperadmin session) {
    // SuperadminLoginView already persisted the session (sessionProvider.loginSuperadmin);
    // the router leaves the login screen on the session change.
    if (mounted) setState(() => _superadminMode = false);
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  Future<void> _openSignup() async {
    await PublicNav.open(context, PublicPage.societySignup);
    final pending = await SocietySignupStore.readPending();
    if (mounted) setState(() => _pendingSignup = pending);
  }

  Future<void> _openSignupStatus() async {
    await PublicNav.open(context, PublicPage.societySignupStatus);
    final pending = await SocietySignupStore.readPending();
    if (mounted) setState(() => _pendingSignup = pending);
  }

  Widget _errorText(String text) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text(text, textAlign: TextAlign.center, style: TextStyle(fontSize: 14, color: context.tokens.destructive)),
      );

  /// Below the form: "Register a new society" and, on wide screens, the superadmin login.
  List<Widget> _otherEntries(bool showSuperadmin) {
    final t = context.tokens;
    return [
      if (Env.societySignupEnabled) ...[
        const SizedBox(height: 24),
        RegisterSocietyCta(onTap: _openSignup),
        const SizedBox(height: 8),
        LoginHint(context.t('login.createSocietyCta'), size: 10, bottom: 0),
        if (_pendingSignup != null)
          Center(
            child: TextButton(
              onPressed: _openSignupStatus,
              style: TextButton.styleFrom(foregroundColor: t.primary, textStyle: const TextStyle(fontSize: 11)),
              child: Text(
                context.tr('Check society signup status', 'सोसाइटी पंजीकरण स्थिति देखें'),
                style: const TextStyle(decoration: TextDecoration.underline),
              ),
            ),
          ),
      ],
      if (showSuperadmin)
        Center(
          child: TextButton(
            onPressed: () => setState(() => _superadminMode = true),
            style: TextButton.styleFrom(foregroundColor: t.mutedForeground, textStyle: const TextStyle(fontSize: 11)),
            child: Text(context.t('login.superadminPlatform'), style: const TextStyle(decoration: TextDecoration.underline)),
          ),
        ),
    ];
  }

  List<Widget> _roleSection() {
    final role = _role;
    return [
      FieldLabel(context.t('login.roleLabel')),
      SelectSheetField<LoginRole>(
        value: role,
        options: const [LoginRole.resident, LoginRole.guard, LoginRole.admin],
        labelOf: (r) => context.t(switch (r) {
          LoginRole.guard => 'login.roleGuard',
          LoginRole.admin => 'login.roleAdmin',
          LoginRole.resident => 'login.roleResident',
        }),
        placeholder: context.t('login.roleLabel'),
        sheetTitle: context.t('login.roleLabel'),
        allowPlaceholder: false,
        onChanged: _onRole,
      ),
      const SizedBox(height: 12),
      if (role == LoginRole.admin) LoginHint(context.t('login.adminUsePassword')),
      if (role == LoginRole.guard) const GuardLoginPreview(),
      LoginModeToggle(
        mode: _loginMode,
        otpDisabled: role == LoginRole.admin,
        onChanged: (m) => setState(() {
          _loginMode = m;
          _myFlats = const [];
          _error = '';
        }),
      ),
      const SizedBox(height: 16),
    ];
  }

  List<Widget> _myFlatsSection() => [
        Text(context.t('login.chooseYourFlat'), style: AppText.bodyMedium(context)),
        const SizedBox(height: 8),
        for (final flat in _myFlats) ...[
          LoginChoiceTile(
            title: flat.flatNumber,
            subtitle: flat.societyName,
            icon: Icons.home_outlined,
            onTap: _loading ? null : () => _enterMyFlat(flat),
          ),
          const SizedBox(height: 8),
        ],
      ];

  Widget _biometricButton() => BiometricQuickButton(onPressed: _handleBiometricLogin, loading: _bioLoading);

  List<Widget> _credentialsForm(LoginSociety society) {
    final t = context.tokens;
    final role = _role;
    final label = switch (role) {
      LoginRole.resident => context.t('common.phone'),
      LoginRole.admin => context.t('admin.adminId'),
      LoginRole.guard => context.t('login.guardId'),
    };
    final placeholder = switch (role) {
      LoginRole.resident => context.t('resident.loginSubtitle'),
      LoginRole.admin => context.t('admin.adminId'),
      LoginRole.guard => context.t('login.guardIdPlaceholder'),
    };
    return [
      AutofillGroup(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (role == LoginRole.resident) ...[
              FieldLabel(context.t('login.flatLabel')),
              TextField(
                controller: _flatNumber,
                style: AppText.mono(context, size: 14),
                autocorrect: false,
                textCapitalization: TextCapitalization.characters,
                textInputAction: TextInputAction.next,
                onChanged: (v) => _persist({'flatNumber': v}),
                decoration: InputDecoration(hintText: context.t('login.flatPlaceholder')),
              ),
              const SizedBox(height: 12),
            ],
            FieldLabel(label),
            TextField(
              controller: _identifier,
              style: AppText.mono(context, size: 14),
              keyboardType: role == LoginRole.resident ? TextInputType.phone : TextInputType.text,
              autofillHints: [role == LoginRole.resident ? AutofillHints.telephoneNumber : AutofillHints.username],
              textCapitalization: role == LoginRole.resident ? TextCapitalization.none : TextCapitalization.characters,
              inputFormatters: role == LoginRole.resident ? null : [_UpperCaseFormatter()],
              textInputAction: TextInputAction.next,
              onChanged: _onIdentifierChanged,
              decoration: InputDecoration(hintText: placeholder),
            ),
            const SizedBox(height: 12),
            FieldLabel(context.t('login.password')),
            TextField(
              controller: _password,
              obscureText: !_showPassword,
              autofillHints: const [AutofillHints.password],
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _handleCredentialLogin(),
              style: TextStyle(fontSize: 14, color: t.foreground),
              decoration: InputDecoration(
                hintText: context.t('login.passwordPlaceholder'),
                suffixIcon: IconButton(
                  icon: Icon(_showPassword ? Icons.visibility_off_outlined : Icons.visibility_outlined, size: 18),
                  color: t.mutedForeground,
                  onPressed: () => setState(() => _showPassword = !_showPassword),
                ),
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      LoginHint(context.t(role == LoginRole.resident ? 'resident.enterBoth' : 'login.enterBoth'), size: 10, bottom: 4),
      if (role == LoginRole.resident)
        LoginHint(context.t('login.passwordSameHouseholdFlow'), size: 10, color: AppTokens.tint(t.mutedForeground, 0.9), bottom: 4),
      if (_error.isNotEmpty) _errorText(_error),
      const SizedBox(height: 12),
      AppButton(
        label: _loading ? context.t('login.loggingIn') : context.t('resident.login'),
        loading: _loading,
        onPressed: _handleCredentialLogin,
      ),
      const SizedBox(height: 4),
      Center(
        child: TextButton(
          onPressed: () => PasswordResetScreen.open(context, userType: resetUserTypeFor(role), societyId: society.id),
          style: TextButton.styleFrom(foregroundColor: t.primary, textStyle: const TextStyle(fontSize: 12)),
          child: Text(context.t('login.forgotPassword'), style: const TextStyle(decoration: TextDecoration.underline)),
        ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final showSuperadmin = showSuperadminEntryForWidth(width);
    final role = _role;
    final society = _society;
    final needsSociety = loginNeedsSociety(role, _loginMode);
    final otp = _loginMode == LoginMode.otp;

    final content = <Widget>[
      const LoginBrandHeader(),
      if (_superadminMode) ...[
        SuperadminLoginView(onLoggedIn: _onSuperadminLoggedIn, onBack: _exitSuperadmin),
      ] else ...[
        ..._roleSection(),
        if (showBiometricLogin(deviceSupported: _bioAvailable, superadminMode: _superadminMode, role: role)) _biometricButton(),
        if (needsSociety) SocietyFinder(value: society, onChanged: _onSociety, find: _societyService.findSociety),
        if (_myFlats.isNotEmpty) ..._myFlatsSection(),
        if (otp && _myFlats.isEmpty && (!needsSociety || society != null))
          OtpLoginFlow(
            key: ValueKey('otp-${role.name}'),
            embedded: true,
            initialPhone: _rememberedPhone,
            onPhoneChange: _onOtpPhoneChange,
            onVerified: _handleOtpVerified,
            title: context.tr('Login with OTP', 'ओटीपी से प्रवेश'),
            subtitle: role == LoginRole.resident ? context.t('resident.loginSubtitle') : context.t('login.guardLogin'),
          ),
        if (!otp && society != null) ..._credentialsForm(society),
        if ((otp || society == null) && _error.isNotEmpty) _errorText(_error),
        ..._otherEntries(showSuperadmin),
      ],
    ];

    return Scaffold(
      body: SafeArea(
        bottom: false,
        // Web: content centred in a min-h-screen column, toggles top-right, footer at the end.
        child: LayoutBuilder(
          builder: (context, viewport) => SingleChildScrollView(
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: viewport.maxHeight),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [LanguageToggle(), SizedBox(width: 8), ThemeToggle()],
                    ),
                  ),
                  Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 384 + 48),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(24, 24, 24, 32),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: content,
                        ),
                      ),
                    ),
                  ),
                  const LoginFooter(),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _UpperCaseFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) =>
      newValue.copyWith(text: newValue.text.toUpperCase());
}
