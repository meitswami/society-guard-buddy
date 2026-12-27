import 'package:flutter/material.dart';

import '../../../core/ui/ui.dart';
import '../../../models/session_models.dart';
import '../../public/public_nav.dart';
import '../data/resident_feedback.dart';

/// Lets a resident ask for their account to be deleted. Google Play and the App Store require this
/// inside the app. The request reaches the support team as a ticket, like feedback does.
class DeleteAccountCard extends StatefulWidget {
  const DeleteAccountCard({super.key, required this.session, this.sendRequest = _sendTicket});

  final SessionResident session;
  final Future<void> Function(SessionResident session) sendRequest;

  static Future<void> _sendTicket(SessionResident s) => const ResidentFeedbackRepository().insertTicket(
        societyId: s.societyId,
        societyName: s.societyName,
        residentId: s.resident.id,
        residentName: s.resident.name,
        flatNumber: s.resident.flatNumber,
        message: 'ACCOUNT DELETION REQUEST: please delete my account and personal data. '
            'Registered phone: ${s.resident.phone}',
        mediaItems: const [],
      );

  @override
  State<DeleteAccountCard> createState() => _DeleteAccountCardState();
}

class _DeleteAccountCardState extends State<DeleteAccountCard> {
  bool _sending = false;
  bool _sent = false;

  Future<void> _request() async {
    final ok = await AppFeedback.confirm(
      context,
      title: context.tr('Delete your account?', 'अपना खाता हटाएँ?'),
      message: context.tr(
          'We will delete your profile and login within 30 days. Your society may keep visitor and payment records. This cannot be undone.',
          'हम 30 दिनों के भीतर आपकी प्रोफ़ाइल और लॉगिन हटा देंगे। आपकी सोसाइटी आगंतुक और भुगतान के रिकॉर्ड रख सकती है। इसे वापस नहीं किया जा सकता।'),
      confirmLabel: context.tr('Send request', 'अनुरोध भेजें'),
      cancelLabel: context.t('swal.no'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    setState(() => _sending = true);
    try {
      await widget.sendRequest(widget.session);
      if (mounted) setState(() => _sent = true);
    } catch (_) {
      if (mounted) {
        AppFeedback.toast(
            context,
            context.tr('Could not send the request. Check your internet and try again.',
                'अनुरोध नहीं भेजा जा सका। इंटरनेट जाँचकर फिर कोशिश करें।'),
            tone: BadgeTone.alert);
      }
    }
    if (mounted) setState(() => _sending = false);
  }

  @override
  Widget build(BuildContext context) {
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SectionTitle(context.tr('Delete account', 'खाता हटाएँ'), icon: Icons.person_remove_outlined),
      const SizedBox(height: 8),
      if (_sent)
        Text(context.tr('Request sent. We will delete your account within 30 days.',
            'अनुरोध भेज दिया गया। हम 30 दिनों के भीतर आपका खाता हटा देंगे।'))
      else
        AppButton.secondary(
          label: _sending
              ? context.tr('Sending…', 'भेज रहे हैं…')
              : context.tr('Request account deletion', 'खाता हटाने का अनुरोध करें'),
          loading: _sending,
          onPressed: _sending ? null : _request,
        ),
      TextButton(
        onPressed: () => PublicNav.open(context, PublicPage.deleteAccount),
        child: Text(context.tr('What is deleted and what is kept', 'क्या हटेगा और क्या रहेगा')),
      ),
    ]);
  }
}
