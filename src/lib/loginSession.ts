import { auditLoginSuccess, auditBiometricLogin } from '@/lib/auditLogger';
import { registerPushUser } from '@/lib/onesignal';

type AppUserType = 'admin' | 'guard' | 'resident';

type LoginSessionOpts = {
  userType: AppUserType;
  userId: string;
  userName: string;
  societyId?: string | null;
  flatNumber?: string;
  method?: string;
};

/** Audit success, and register this browser for push (asks for the notification permission). */
export function completeLoginSession(opts: LoginSessionOpts) {
  auditLoginSuccess(opts.userType, opts.userId, opts.userName, opts.method);
  void registerPushUser({
    userType: opts.userType,
    userId: opts.userId,
    userName: opts.userName,
    flatNumber: opts.flatNumber,
    societyId: opts.societyId,
  });
}

/** Same as completeLoginSession but records a biometric login audit event. */
export function completeBiometricLoginSession(opts: Omit<LoginSessionOpts, 'method'>) {
  auditBiometricLogin(opts.userType, opts.userId, opts.userName);
  void registerPushUser({
    userType: opts.userType,
    userId: opts.userId,
    userName: opts.userName,
    flatNumber: opts.flatNumber,
    societyId: opts.societyId,
  });
}
