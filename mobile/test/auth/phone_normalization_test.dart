import 'package:flutter_test/flutter_test.dart';
import 'package:kutumbika_mobile/features/auth/data/login_logic.dart';

void main() {
  group('normalizeLoginPhone (web residentLoginOnboarding)', () {
    test('last 10 digits / digits only', () {
      expect(normalizeLoginPhone('+91 98765-43210'), '9876543210');
      expect(normalizeLoginPhone('919876543210'), '9876543210');
      expect(normalizeLoginPhone('98765'), '98765');
      expect(normalizeLoginPhone(''), '');
    });
  });

  group('phone input boxes keep the first 10 digits', () {
    test('phoneInputDigits', () {
      expect(phoneInputDigits('98a76-54 3210 99'), '9876543210');
      expect(phoneInputDigits('12'), '12');
    });
    test('credential identifier: resident phone normalised, ids trimmed', () {
      expect(credentialIdentifier(LoginRole.resident, ' +91 98765 43210 '), '9876543210');
      expect(credentialIdentifier(LoginRole.guard, ' g001 '), 'g001');
    });
  });
}
