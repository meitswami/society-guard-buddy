import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/ui/ui.dart';
import '../../services/auth_service.dart';
import 'data/login_logic.dart';

/// Port of web `PasswordResetFlow` (full-screen overlay on the login page): asks the society's
/// admin to set a new password. The answer never reveals whether an account exists.
class PasswordResetScreen extends StatefulWidget {
  const PasswordResetScreen({super.key, required this.userType, required this.societyId});

  final ResetUserType userType;
  final String societyId;

  static Future<void> open(BuildContext context, {required ResetUserType userType, required String societyId}) =>
      Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => PasswordResetScreen(userType: userType, societyId: societyId)),
      );

  @override
  State<PasswordResetScreen> createState() => _PasswordResetScreenState();
}

class _PasswordResetScreenState extends State<PasswordResetScreen> {
  final _identifier = TextEditingController();
  ResetMethod _method = ResetMethod.phone;
  bool _loading = false;
  bool _sent = false;

  ResetUserType get _type => widget.userType;

  @override
  void dispose() {
    _identifier.dispose();
    super.dispose();
  }

  void _toastError(String message) => AppFeedback.toast(context, message, tone: BadgeTone.alert);

  Future<void> _requestReset() async {
    final identifier = _identifier.text.trim();
    if (identifier.isEmpty) {
      return _toastError(_method == ResetMethod.email
          ? context.tr('Enter your email', 'अपना ई-मेल दर्ज करें')
          : context.tr('Enter your phone number or ID', 'अपना फोन नंबर या पहचान दर्ज करें'));
    }
    setState(() => _loading = true);
    try {
      await AuthService().requestPasswordReset(societyId: widget.societyId, kind: _type.name, identifier: identifier);
      if (mounted) setState(() => _sent = true);
    } catch (_) {
      if (mounted) _toastError(context.t('login.connectionProblem'));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  (IconData, String, String) _header(BuildContext c) => _sent
      ? (
          Icons.check_circle_outline,
          c.tr('Request Sent', 'अनुरोध भेजा गया'),
          c.tr(
            'If this account exists, your society admin has been asked to set a new password. Contact them to get it.',
            'यदि यह खाता मौजूद है, तो आपके सोसाइटी प्रशासक से नया कूटशब्द बनाने को कहा गया है। उसे पाने के लिए उनसे संपर्क करें।',
          ),
        )
      : (
          Icons.mail_outline,
          c.tr('Reset Password', 'कूटशब्द रीसेट करें'),
          c.tr('Your society admin will set a new password for you', 'आपका सोसाइटी प्रशासक आपके लिए नया कूटशब्द बनाएगा'),
        );

  String get _phoneTabLabel => switch (_type) {
        ResetUserType.admin => context.t('admin.adminId'),
        ResetUserType.guard => context.tr('Guard ID / Phone', 'गार्ड पहचान / फोन'),
        ResetUserType.resident => context.t('common.phone'),
      };

  String get _placeholder {
    if (_method == ResetMethod.email) return context.tr('Email address', 'ई-मेल पता');
    return switch (_type) {
      ResetUserType.admin => context.t('admin.adminId'),
      ResetUserType.guard => context.tr('Guard ID or 10-digit phone', 'गार्ड पहचान या 10 अंकों का फोन'),
      ResetUserType.resident => context.tr('10-digit phone number', '10 अंकों का फोन नंबर'),
    };
  }

  Widget _methodButton(ResetMethod m, IconData icon, String label) {
    final t = context.tokens;
    final active = _method == m;
    return Expanded(
      child: Material(
        color: active ? t.primary : t.secondary,
        borderRadius: BorderRadius.circular(AppTokens.radiusSm),
        child: InkWell(
          borderRadius: BorderRadius.circular(AppTokens.radiusSm),
          onTap: () => setState(() {
            _method = m;
            _identifier.clear();
          }),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 9),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 14, color: active ? t.primaryForeground : t.secondaryForeground),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    label,
                    overflow: TextOverflow.ellipsis,
                    style:
                        TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: active ? t.primaryForeground : t.secondaryForeground),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _inputStep() {
    final residentPhone = _method == ResetMethod.phone && _type == ResetUserType.resident;
    return [
      Row(
        children: [
          _methodButton(ResetMethod.phone, Icons.phone_outlined, _phoneTabLabel),
          const SizedBox(width: 8),
          _methodButton(ResetMethod.email, Icons.mail_outline, context.tr('Email', 'ई-मेल')),
        ],
      ),
      const SizedBox(height: 16),
      AppTextField(
        controller: _identifier,
        hint: _placeholder,
        caps: false,
        keyboardType:
            _method == ResetMethod.email ? TextInputType.emailAddress : (residentPhone ? TextInputType.phone : TextInputType.text),
        maxLength: residentPhone ? 10 : null,
        inputFormatters: [_ResetIdentifierFormatter(method: _method, userType: _type)],
        textInputAction: TextInputAction.send,
        onSubmitted: (_) => _requestReset(),
      ),
      const SizedBox(height: 16),
      AppButton(
        label: context.tr('Ask admin for a new password', 'प्रशासक से नया कूटशब्द माँगें'),
        loading: _loading,
        onPressed: _requestReset,
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final (icon, title, subtitle) = _header(context);
    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, c) => SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: c.maxHeight - 48),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 384),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: () => Navigator.of(context).maybePop(),
                          style: TextButton.styleFrom(
                            foregroundColor: t.mutedForeground,
                            padding: EdgeInsets.zero,
                            textStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w400),
                          ),
                          icon: const Icon(Icons.arrow_back, size: 16),
                          label: Text(context.tr('Back to Login', 'प्रवेश पर वापस')),
                        ),
                      ),
                      const SizedBox(height: 24),
                      Center(
                        child: Container(
                          width: 64,
                          height: 64,
                          decoration: BoxDecoration(
                            color: AppTokens.tint(t.primary, 0.10),
                            borderRadius: BorderRadius.circular(AppTokens.radiusXl),
                          ),
                          child: Icon(icon, size: 32, color: t.primary),
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(title, textAlign: TextAlign.center, style: AppText.pageTitle(context)),
                      const SizedBox(height: 4),
                      Text(subtitle, textAlign: TextAlign.center, style: AppText.body(context).copyWith(color: t.mutedForeground)),
                      const SizedBox(height: 32),
                      if (_sent)
                        AppButton(
                          label: context.tr('Back to Login', 'प्रवेश पर वापस'),
                          onPressed: () => Navigator.of(context).maybePop(),
                        )
                      else
                        ..._inputStep(),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Applies web `PasswordResetFlow` identifier rules while typing.
class _ResetIdentifierFormatter extends TextInputFormatter {
  const _ResetIdentifierFormatter({required this.method, required this.userType});

  final ResetMethod method;
  final ResetUserType userType;

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final next = sanitizeResetIdentifier(method: method, userType: userType, input: newValue.text);
    if (next == newValue.text) return newValue;
    // Web guard input ignores non-matching edits only for digits > 10; otherwise uppercases.
    return TextEditingValue(text: next, selection: TextSelection.collapsed(offset: next.length));
  }
}
