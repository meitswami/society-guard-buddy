import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/ui/ui.dart';
import '../../../services/society_service.dart';

/// Web `SocietyFinder`: finds the society by its name or login code. There is no full list to
/// browse before login.
class SocietyFinder extends StatefulWidget {
  const SocietyFinder({super.key, required this.value, required this.onChanged, required this.find});

  final LoginSociety? value;
  final ValueChanged<LoginSociety?> onChanged;
  final Future<List<LoginSociety>> Function(String query) find;

  @override
  State<SocietyFinder> createState() => _SocietyFinderState();
}

enum _SearchState { idle, searching, done, failed }

class _SocietyFinderState extends State<SocietyFinder> {
  final _query = TextEditingController();
  Timer? _timer;
  List<LoginSociety> _matches = const [];
  _SearchState _state = _SearchState.idle;

  @override
  void dispose() {
    _timer?.cancel();
    _query.dispose();
    super.dispose();
  }

  void _onQuery(String text) {
    final typed = text.trim();
    _timer?.cancel();
    setState(() {
      _matches = const [];
      _state = typed.length < 3 ? _SearchState.idle : _SearchState.searching;
    });
    if (typed.length >= 3) _timer = Timer(const Duration(milliseconds: 400), () => _search(typed));
  }

  Future<void> _search(String typed) async {
    List<LoginSociety>? rows;
    try {
      rows = await widget.find(typed);
    } catch (e) {
      debugPrint('[findSociety] $e');
    }
    // Another text was typed in the meantime.
    if (!mounted || _query.text.trim() != typed) return;
    setState(() {
      _matches = rows ?? const [];
      _state = rows == null ? _SearchState.failed : _SearchState.done;
    });
  }

  void _choose(LoginSociety? society) {
    _query.clear();
    setState(() {
      _matches = const [];
      _state = _SearchState.idle;
    });
    widget.onChanged(society);
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final value = widget.value;
    if (value != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FieldLabel(context.t('login.societyLabel')),
          Container(
            padding: const EdgeInsets.only(left: 12),
            decoration: BoxDecoration(
              color: AppTokens.tint(t.primary, 0.05),
              border: Border.all(color: AppTokens.tint(t.primary, 0.3)),
              borderRadius: BorderRadius.circular(AppTokens.radiusSm),
            ),
            child: Row(
              children: [
                Icon(Icons.check, size: 18, color: t.primary),
                const SizedBox(width: 8),
                Expanded(child: Text(value.name, overflow: TextOverflow.ellipsis, style: AppText.bodyMedium(context))),
                TextButton(onPressed: () => _choose(null), child: Text(context.t('login.changeSociety'))),
              ],
            ),
          ),
          const SizedBox(height: 16),
        ],
      );
    }

    final message = context.t(switch (_state) {
      _SearchState.idle => 'login.societySearchHint',
      _SearchState.searching => 'app.loading',
      _SearchState.failed => 'login.connectionProblem',
      _SearchState.done => _matches.isEmpty ? 'login.societyNoMatch' : 'login.societyPickMatch',
    });
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FieldLabel(context.t('login.societyLabel')),
        TextField(
          controller: _query,
          autocorrect: false,
          textInputAction: TextInputAction.search,
          onChanged: _onQuery,
          decoration: InputDecoration(
            hintText: context.t('login.societySearchPlaceholder'),
            prefixIcon: const Icon(Icons.apartment_outlined, size: 20),
          ),
        ),
        const SizedBox(height: 8),
        for (final s in _matches) ...[
          LoginChoiceTile(title: s.name, subtitle: s.city, onTap: () => _choose(s)),
          const SizedBox(height: 8),
        ],
        Text(
          message,
          style: TextStyle(fontSize: 12, height: 1.4, color: _state == _SearchState.failed ? t.destructive : t.mutedForeground),
        ),
        const SizedBox(height: 16),
      ],
    );
  }
}

/// One society or flat to tap on the login screen.
class LoginChoiceTile extends StatelessWidget {
  const LoginChoiceTile({super.key, required this.title, this.subtitle, this.icon, required this.onTap});

  final String title;
  final String? subtitle;
  final IconData? icon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return OutlinedButton(
      onPressed: onTap,
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        side: BorderSide(color: t.border),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppTokens.radiusSm)),
        alignment: Alignment.centerLeft,
      ),
      child: Row(
        children: [
          if (icon != null) ...[Icon(icon, size: 20, color: t.primary), const SizedBox(width: 12)],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: AppText.bodyMedium(context)),
                if (subtitle?.isNotEmpty ?? false) Text(subtitle!, style: AppText.caption(context)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
