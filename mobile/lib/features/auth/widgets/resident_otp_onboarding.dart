import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../../../core/ui/ui.dart';
import '../../../models/resident_user.dart';
import '../../../services/auth_service.dart';
import '../../../utils/member_categories.dart';

/// Result of a resident login (web `ResidentLoginPayload`).
class ResidentLoginResult {
  const ResidentLoginResult(this.user, {required this.societyId, required this.societyName, this.openFamilyTab = false});
  final ResidentUser user;
  final String societyId;
  final String societyName;

  /// The first primary of an empty flat lands on the Family tab (web `openFamilyTab`).
  final bool openFamilyTab;
}

typedef JoinFlat = Future<LoginReply> Function(String step, Map<String, dynamic> details);

/// Port of web `finishResidentLogin`. Asks a phone that is new on the flat for its name and
/// relation (the web dialogs, here as bottom sheets), and lets the database add the household
/// member and the login.
class ResidentLoginFinisher {
  ResidentLoginFinisher._();

  /// Null when the person stops or cannot log in; a message has been shown then, or its
  /// translation key was passed to [onError].
  static Future<ResidentLoginResult?> run(
    BuildContext context,
    LoginReply reply, {
    required JoinFlat joinFlat,
    required void Function(String errorKey) onError,
  }) async {
    var current = reply;
    var step = reply.status == 'new_household_member' ? reply.step : null;
    final firstLogin = step == 'first_primary';

    if (step == 'no_primary') {
      await AppFeedback.error(context,
          title: context.t('login.onboard.noPrimaryTitle'), message: context.t('login.onboard.noPrimaryBody'));
      return null;
    }
    if (step == 'claim_primary') {
      final isPrimary = await AppFeedback.confirm(
        context,
        title: context.t('login.onboard.claimPrimaryTitle', {'name': reply.name ?? ''}),
        message: context.t('login.onboard.claimPrimaryBody'),
        confirmLabel: context.t('swal.yes'),
        cancelLabel: context.t('swal.no'),
      );
      if (!context.mounted) return null;
      if (!isPrimary) step = 'new_member';
    }
    if (step != null) {
      final details = await _askDetails(context, step);
      if (details == null) return null;
      current = await joinFlat(step, details);
      if (!context.mounted) return null;
      if (current.status != 'ok' && current.status != 'staff_no_app') {
        await AppFeedback.error(context, title: context.t('login.onboard.saveFailed'));
        return null;
      }
    }

    if (current.status == 'staff_no_app') {
      await _info(context, context.t('login.onboard.staffNoAppTitle'), context.t('login.onboard.staffNoAppBody'));
      return null;
    }
    final row = current.row;
    if (current.status != 'ok' || row == null) {
      onError(loginErrorKey(current.status));
      return null;
    }
    return ResidentLoginResult(
      ResidentUser.fromRow(row),
      societyId: row['society_id'] as String,
      societyName: (row['society_name'] as String?) ?? '',
      openFamilyTab: firstLogin,
    );
  }

  /// The `app_join_flat` answers for [step]; null when the person cancels.
  static Future<Map<String, dynamic>?> _askDetails(BuildContext context, String step) async {
    if (step == 'first_primary') {
      final first = await _FirstPrimarySheet.show(context);
      return first == null ? null : {'p_name': first.name, 'p_gender': first.gender};
    }
    if (step != 'new_member') return const {};

    final member = await _NewMemberSheet.show(context);
    if (member == null || !context.mounted) return null;
    _StaffExtra? extra;
    if (isRestrictedMemberCategory(member.relation)) {
      extra = await _StaffExtraSheet.show(context);
      if (extra == null) return null;
    }
    return {
      'p_name': member.name,
      'p_gender': member.gender,
      'p_relation': member.relation,
      if (extra != null) ...{
        'p_id_front': extra.idPhotoFront,
        'p_id_back': extra.idPhotoBack,
        'p_police': extra.policeVerification,
      },
    };
  }

  static Future<void> _info(BuildContext context, String title, String message) {
    final t = context.tokens;
    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: Icon(Icons.info_outline_rounded, color: t.primary, size: 44),
        title: Text(title, textAlign: TextAlign.center),
        content: Text(message, textAlign: TextAlign.center),
        actionsAlignment: MainAxisAlignment.center,
        actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// Sheets
// -----------------------------------------------------------------------------

const _genders = ['Male', 'Female', 'Other'];

String _genderLabel(BuildContext c, String g) => switch (g) {
      'Male' => c.tr('Male', 'पुरुष'),
      'Female' => c.tr('Female', 'महिला'),
      _ => c.tr('Other', 'अन्य'),
    };

/// Web `RELATION_OPTIONS_HTML` (Household / Staff-service groups; `owner` first = default).
const _householdRelations = ['owner', 'spouse', 'son', 'daughter', 'father', 'mother', 'family', 'tenant', 'other'];
const _staffRelations = ['cook', 'maid', 'washerman', 'newspaper', 'driver'];

String _relationLabel(BuildContext c, String r) => switch (r) {
      'owner' => c.tr('Owner', 'मालिक'),
      'spouse' => c.tr('Spouse', 'जीवनसाथी'),
      'son' => c.tr('Son', 'पुत्र'),
      'daughter' => c.tr('Daughter', 'पुत्री'),
      'father' => c.tr('Father', 'पिता'),
      'mother' => c.tr('Mother', 'माता'),
      'family' => c.tr('Family', 'परिवार'),
      'tenant' => c.tr('Tenant', 'किरायेदार'),
      'other' => c.tr('Other', 'अन्य'),
      'cook' => c.tr('Cook', 'रसोइया'),
      'maid' => c.tr('Maid', 'घरेलू सहायिका'),
      'washerman' => c.tr('Washerman', 'धोबी'),
      'newspaper' => c.tr('Newspaper', 'अख़बार वाला'),
      'driver' => c.tr('Driver', 'चालक'),
      _ => r,
    };

/// Shared bottom-sheet frame: title, body text, fields, validation line, Cancel / Save.
class _SheetFrame extends StatelessWidget {
  const _SheetFrame({required this.title, required this.body, required this.children, required this.onSave, this.validation});

  final String title;
  final String body;
  final List<Widget> children;
  final VoidCallback onSave;
  final String? validation;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(title, style: AppText.pageTitle(context).copyWith(fontSize: 18)),
              const SizedBox(height: 8),
              Text(body, style: AppText.body(context).copyWith(color: AppTokens.tint(t.foreground, 0.9))),
              const SizedBox(height: 16),
              ...children,
              if (validation != null) ...[
                const SizedBox(height: 12),
                NoticeBanner(message: validation!, tone: BadgeTone.alert, icon: Icons.error_outline),
              ],
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(child: AppButton.secondary(label: context.t('common.cancel'), onPressed: () => Navigator.pop(context))),
                  const SizedBox(width: 12),
                  Expanded(child: AppButton(label: context.t('common.save'), onPressed: onSave)),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FirstPrimary {
  const _FirstPrimary(this.name, this.gender);
  final String name;
  final String gender;
}

class _FirstPrimarySheet extends StatefulWidget {
  const _FirstPrimarySheet();

  static Future<_FirstPrimary?> show(BuildContext context) => showModalBottomSheet<_FirstPrimary>(
        context: context,
        isScrollControlled: true,
        isDismissible: false,
        builder: (_) => const _FirstPrimarySheet(),
      );

  @override
  State<_FirstPrimarySheet> createState() => _FirstPrimarySheetState();
}

class _FirstPrimarySheetState extends State<_FirstPrimarySheet> {
  final _name = TextEditingController();
  String? _gender;
  String? _validation;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _save() {
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _validation = context.t('login.onboard.nameRequired'));
      return;
    }
    Navigator.pop(context, _FirstPrimary(name, _gender ?? ''));
  }

  @override
  Widget build(BuildContext context) {
    return _SheetFrame(
      title: context.t('login.onboard.firstPrimaryTitle'),
      body: context.t('login.onboard.firstPrimaryBody'),
      validation: _validation,
      onSave: _save,
      children: [
        AppTextField(controller: _name, hint: context.t('login.onboard.fullName'), maxLength: 120, caps: false, autofocus: true),
        const SizedBox(height: 8),
        AppDropdown<String>(
          items: _genders,
          value: _gender,
          hint: context.t('login.onboard.genderOptional'),
          labelOf: (g) => _genderLabel(context, g),
          onChanged: (v) => setState(() => _gender = v),
        ),
      ],
    );
  }
}

class _NewMember {
  const _NewMember(this.name, this.relation, this.gender);
  final String name;
  final String relation;
  final String gender;
}

class _NewMemberSheet extends StatefulWidget {
  const _NewMemberSheet();

  static Future<_NewMember?> show(BuildContext context) => showModalBottomSheet<_NewMember>(
        context: context,
        isScrollControlled: true,
        isDismissible: false,
        builder: (_) => const _NewMemberSheet(),
      );

  @override
  State<_NewMemberSheet> createState() => _NewMemberSheetState();
}

class _NewMemberSheetState extends State<_NewMemberSheet> {
  final _name = TextEditingController();
  String _relation = 'owner';
  String? _gender;
  String? _validation;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _save() {
    final name = _name.text.trim();
    String? problem;
    if (name.isEmpty) {
      problem = context.t('login.onboard.nameRequired');
    } else if (_relation.isEmpty) {
      problem = context.t('login.onboard.relationRequired');
    } else if ((_gender ?? '').isEmpty) {
      problem = context.t('login.onboard.genderRequired');
    }
    if (problem != null) {
      setState(() => _validation = problem);
      return;
    }
    Navigator.pop(context, _NewMember(name, _relation, _gender!));
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return _SheetFrame(
      title: context.t('login.onboard.newMemberTitle'),
      body: context.t('login.onboard.newMemberBody'),
      validation: _validation,
      onSave: _save,
      children: [
        AppTextField(controller: _name, hint: context.t('login.onboard.fullName'), caps: false, autofocus: true),
        const SizedBox(height: 8),
        DropdownButtonFormField<String>(
          key: ValueKey(_relation),
          initialValue: _relation,
          isExpanded: true,
          dropdownColor: t.card,
          style: TextStyle(fontSize: 14, color: t.foreground),
          items: [
            DropdownMenuItem<String>(
              enabled: false,
              value: '__household',
              child: Text(context.tr('Household', 'परिवार'), style: AppText.fieldLabel(context)),
            ),
            for (final r in _householdRelations) DropdownMenuItem(value: r, child: Text('   ${_relationLabel(context, r)}')),
            DropdownMenuItem<String>(
              enabled: false,
              value: '__staff',
              child: Text(context.tr('Staff / service', 'कर्मचारी / सेवा'), style: AppText.fieldLabel(context)),
            ),
            for (final r in _staffRelations) DropdownMenuItem(value: r, child: Text('   ${_relationLabel(context, r)}')),
          ],
          selectedItemBuilder: (ctx) => [
            const SizedBox.shrink(),
            for (final r in _householdRelations) Align(alignment: Alignment.centerLeft, child: Text(_relationLabel(ctx, r))),
            const SizedBox.shrink(),
            for (final r in _staffRelations) Align(alignment: Alignment.centerLeft, child: Text(_relationLabel(ctx, r))),
          ],
          onChanged: (v) {
            if (v != null && !v.startsWith('__')) setState(() => _relation = v);
          },
        ),
        const SizedBox(height: 8),
        AppDropdown<String>(
          items: _genders,
          value: _gender,
          hint: context.t('login.onboard.selectGender'),
          labelOf: (g) => _genderLabel(context, g),
          onChanged: (v) => setState(() => _gender = v),
        ),
      ],
    );
  }
}

class _StaffExtra {
  const _StaffExtra(this.idPhotoFront, this.idPhotoBack, this.policeVerification);
  final String idPhotoFront;
  final String idPhotoBack;
  final String policeVerification;
}

class _StaffExtraSheet extends StatefulWidget {
  const _StaffExtraSheet();

  static Future<_StaffExtra?> show(BuildContext context) => showModalBottomSheet<_StaffExtra>(
        context: context,
        isScrollControlled: true,
        isDismissible: false,
        builder: (_) => const _StaffExtraSheet(),
      );

  @override
  State<_StaffExtraSheet> createState() => _StaffExtraSheetState();
}

class _StaffExtraSheetState extends State<_StaffExtraSheet> {
  String? _front;
  String? _back;
  String _police = 'pending';
  String? _validation;

  /// Picks an image and returns it as a JPEG data URL (web stores `FileReader` data URLs).
  Future<String?> _pick() async {
    final source = await showModalBottomSheet<ImageSource>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: Text(ctx.tr('Camera', 'कैमरा')),
              onTap: () => Navigator.pop(ctx, ImageSource.camera),
            ),
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: Text(ctx.tr('Gallery', 'गैलरी')),
              onTap: () => Navigator.pop(ctx, ImageSource.gallery),
            ),
          ],
        ),
      ),
    );
    if (source == null) return null;
    try {
      final file = await ImagePicker().pickImage(source: source, maxWidth: 1280, maxHeight: 1280, imageQuality: 75);
      if (file == null) return null;
      final bytes = await file.readAsBytes();
      final mime = file.mimeType ?? (file.name.toLowerCase().endsWith('.png') ? 'image/png' : 'image/jpeg');
      return 'data:$mime;base64,${base64Encode(bytes)}';
    } catch (_) {
      if (mounted) AppFeedback.toast(context, context.t('login.onboard.saveFailed'), tone: BadgeTone.alert);
      return null;
    }
  }

  void _save() {
    if (_front == null) {
      setState(() => _validation = context.t('login.onboard.idFrontRequired'));
      return;
    }
    Navigator.pop(context, _StaffExtra(_front!, _back ?? '', _police));
  }

  Widget _photoField(String label, String? value, ValueChanged<String?> onPicked) {
    final t = context.tokens;
    final bytes = value == null ? null : base64Decode(value.substring(value.indexOf(',') + 1));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(label, style: AppText.caption(context).copyWith(color: t.foreground)),
        const SizedBox(height: 6),
        Row(
          children: [
            if (bytes != null) ...[
              ClipRRect(
                borderRadius: BorderRadius.circular(AppTokens.radiusSm),
                child: Image.memory(bytes, width: 56, height: 56, fit: BoxFit.cover),
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: AppButton.secondary(
                label: bytes == null ? context.tr('Choose photo', 'फोटो चुनें') : context.tr('Change photo', 'फोटो बदलें'),
                icon: Icons.add_a_photo_outlined,
                dense: true,
                onPressed: () async {
                  final picked = await _pick();
                  if (picked != null) onPicked(picked);
                },
              ),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return _SheetFrame(
      title: context.t('login.onboard.staffExtraTitle'),
      body: context.t('login.onboard.staffExtraBody'),
      validation: _validation,
      onSave: _save,
      children: [
        _photoField(context.t('login.onboard.idFront'), _front, (v) => setState(() => _front = v)),
        const SizedBox(height: 12),
        _photoField(context.t('login.onboard.idBackOptional'), _back, (v) => setState(() => _back = v)),
        const SizedBox(height: 12),
        AppDropdown<String>(
          items: const ['pending', 'submitted', 'verified'],
          value: _police,
          labelOf: (p) => switch (p) {
            'submitted' => context.tr('Police: Submitted', 'पुलिस: जमा'),
            'verified' => context.tr('Police: Verified', 'पुलिस: सत्यापित'),
            _ => context.tr('Police: Pending', 'पुलिस: लंबित'),
          },
          onChanged: (v) => setState(() => _police = v ?? 'pending'),
        ),
      ],
    );
  }
}
