import { useState, useEffect } from 'react';
import { Link } from 'react-router-dom';
import { ArrowRight, Building2, Home, Shield, Eye, EyeOff, Fingerprint, Phone } from 'lucide-react';
import SuperadminLoginForm from '@/components/SuperadminLoginForm';
import ThemeToggle from '@/components/ThemeToggle';
import LanguageToggle from '@/components/LanguageToggle';
import { useLanguage } from '@/i18n/LanguageContext';
import {
  fetchMyFlats,
  loginAdmin,
  loginErrorKey,
  loginGuard,
  loginGuardByPhone,
  loginResident,
  loginResidentByPhone,
  loginWithDeviceKey,
  type GuardLoginRow,
  type MyFlat,
  type ResidentLoginRow,
} from '@/lib/appLogin';
import { endServerSession } from '@/lib/deviceSession';
import type { LoginSociety } from '@/lib/societiesLogin';
import { useStore } from '@/store/useStore';
import { useBiometric } from '@/hooks/useBiometric';
import { auditLoginFailed } from '@/lib/auditLogger';
import { completeLoginSession, completeBiometricLoginSession } from '@/lib/loginSession';
import { checkSocietyGeofence } from '@/lib/geofenceUtils';
import PasswordResetFlow from '@/components/PasswordResetFlow';
import OTPLoginFlow from '@/components/OTPLoginFlow';
import { LoginFooter } from '@/components/LoginFooter';
import SocietyFinder from '@/components/SocietyFinder';
import { permissionsFromAdminJoin, type AdminPanelPermissions } from '@/lib/adminPermissions';
import { useShowSuperadminLogin } from '@/hooks/use-show-superadmin-login';
import { finishResidentLogin, normalizeLoginPhone, type ResidentLoginPayload } from '@/lib/residentLoginOnboarding';
import GuardLoginPreview from '@/components/GuardLoginPreview';
import { readLoginRemember, writeLoginRemember } from '@/lib/loginRemember';

interface Props {
  onGuardLogin: () => void;
  onResidentLogin: (resident: { id: string; name: string; phone: string; flatId: string; flatNumber: string }) => void;
  onAdminLogin: (admin: {
    id: string;
    name: string;
    adminId: string;
    societyId: string | null;
    permissions: AdminPanelPermissions;
  }) => void;
  onSuperadminLogin: (sa: { id: string; name: string; username: string }) => void;
}

type LoginRole = 'guard' | 'admin' | 'resident';

const UnifiedLoginPage = ({ onGuardLogin, onResidentLogin, onAdminLogin, onSuperadminLogin }: Props) => {
  const { t } = useLanguage();
  const { login, establishGuardSession, setSocietyId, loadGuards } = useStore();
  const showSuperadminEntry = useShowSuperadminLogin();
  const [remembered] = useState(readLoginRemember);
  const [loginRole, setLoginRole] = useState<LoginRole>(remembered?.role ?? 'resident');
  const [society, setSociety] = useState<LoginSociety | null>(
    remembered?.societyId && remembered.societyName ? { id: remembered.societyId, name: remembered.societyName } : null,
  );
  const [flatNumber, setFlatNumber] = useState(remembered?.flatNumber ?? '');
  /** Own flats to choose from after an OTP, when there is more than one. */
  const [myFlats, setMyFlats] = useState<MyFlat[]>([]);
  const [superadminMode, setSuperadminMode] = useState(false);
  const [loginMode, setLoginMode] = useState<'credentials' | 'otp'>(loginRole === 'admin' ? 'credentials' : 'otp');
  const [identifier, setIdentifier] = useState(loginRole === 'resident' ? (remembered?.phone ?? '') : '');
  const [password, setPassword] = useState('');
  const [showPassword, setShowPassword] = useState(false);
  const [error, setError] = useState('');
  const [loading, setLoading] = useState(false);
  const [showResetFlow, setShowResetFlow] = useState(false);
  const { isAvailable, authenticate, loading: bioLoading } = useBiometric();
  const [bioAvailable, setBioAvailable] = useState(false);
  const [rememberedPhone, setRememberedPhone] = useState(remembered?.phone ?? '');
  // An OTP tells the server who the resident is, so it can find the flat and society itself.
  const needsSociety = loginRole !== 'resident' || loginMode === 'credentials';

  useEffect(() => {
    isAvailable().then(setBioAvailable);
  }, []);

  const checkGeofence = async (societyId: string): Promise<boolean> => {
    const result = await checkSocietyGeofence(societyId, 'permissive');
    // The guard was already logged in on the server to read the allowed area.
    if (!result.ok) void endServerSession();
    return result.ok;
  };

  const enterAsResident = (resident: ResidentLoginPayload) => {
    if (resident.openFamilyTab) {
      try {
        sessionStorage.setItem('sgb_open_family_tab', '1');
      } catch {
        /* ignore */
      }
    }
    completeLoginSession({
      userType: 'resident',
      userId: resident.id,
      userName: resident.name,
      flatNumber: resident.flatNumber,
      societyId: resident.societyId,
    });
    setSocietyId(resident.societyId);
    writeLoginRemember({ role: 'resident', flatNumber: resident.flatNumber, phone: resident.phone });
    onResidentLogin({
      id: resident.id,
      name: resident.name,
      phone: resident.phone,
      flatId: resident.flatId,
      flatNumber: resident.flatNumber,
    });
  };

  const enterMyFlat = async (flat: MyFlat) => {
    setLoading(true);
    const resident = await finishResidentLogin(await loginResidentByPhone(flat.flat_id), t, setError);
    setLoading(false);
    if (!resident) return;
    writeLoginRemember({ societyId: flat.society_id, societyName: flat.society_name });
    enterAsResident(resident);
  };

  const handleOtpVerified = async (phone: string) => {
    setError('');
    if (loginRole === 'resident') {
      const { status, flats } = await fetchMyFlats();
      if (status !== 'ok') setError(t(status === 'ask_admin' ? 'login.phoneNotRegistered' : loginErrorKey(status)));
      else if (flats.length === 1) await enterMyFlat(flats[0]);
      else setMyFlats(flats);
      return;
    }
    if (!society) {
      setError(t('login.pickSocietyFirst'));
      return;
    }
    const normalized = normalizeLoginPhone(phone);

    if (loginRole === 'guard') {
      const result = await loginGuardByPhone(society.id);
      if (result.status !== 'ok') {
        setError(t(result.status === 'invalid' ? 'login.guardOtpPhoneNotRegistered' : loginErrorKey(result.status)));
        return;
      }
      const guard = result.row;
      const withinFence = await checkGeofence(society.id);
      if (!withinFence) {
        setError(t('admin.geofenceBlocked'));
        return;
      }
      setSocietyId(society.id);
      const success = await establishGuardSession({
        guard_id: guard.guard_id,
        name: guard.name,
      });
      if (success) {
        completeLoginSession({
          userType: 'guard',
          userId: guard.guard_id,
          userName: guard.name,
          societyId: society.id,
          method: 'otp',
        });
        writeLoginRemember({ role: 'guard', phone: normalized });
        onGuardLogin();
      } else {
        setError(t('login.invalidCredentials'));
      }
      return;
    }
  };

  const handleCredentialLogin = async (e: React.FormEvent) => {
    e.preventDefault();
    setError('');
    if (!society) {
      setError(t('login.pickSocietyFirst'));
      return;
    }
    if (!identifier || !password) {
      setError(t('login.enterBoth'));
      return;
    }
    setLoading(true);

    const idRaw = identifier.trim();
    const id = loginRole === 'resident' ? normalizeLoginPhone(idRaw) : idRaw;

    if (loginRole === 'admin') {
      const result = await loginAdmin(society.id, idRaw, password);
      const admin = result.row;
      if (admin) {
        setSocietyId(society.id);
        setLoading(false);
        completeLoginSession({
          userType: 'admin',
          userId: admin.id,
          userName: admin.name,
          societyId: society.id,
        });
        onAdminLogin({
          id: admin.id,
          name: admin.name,
          adminId: admin.admin_id,
          societyId: admin.society_id,
          permissions: permissionsFromAdminJoin(admin),
        });
        return;
      }
      auditLoginFailed('admin', idRaw);
      setError(t(loginErrorKey(result.status)));
      setLoading(false);
      return;
    }

    if (loginRole === 'guard') {
      const result = await loginGuard(society.id, idRaw, password);
      const guard = result.row;
      if (guard) {
        const withinFence = await checkGeofence(society.id);
        if (!withinFence) {
          setError(t('admin.geofenceBlocked'));
          setLoading(false);
          return;
        }
        setSocietyId(society.id);
        await loadGuards();
        const success = await login(guard.guard_id);
        setLoading(false);
        if (success) {
          completeLoginSession({
            userType: 'guard',
            userId: guard.guard_id,
            userName: guard.name,
            societyId: society.id,
          });
          onGuardLogin();
        } else {
          setError(t('login.invalidCredentials'));
        }
        return;
      }
      auditLoginFailed('guard', idRaw);
      setError(t(loginErrorKey(result.status)));
      setLoading(false);
      return;
    }

    if (!flatNumber.trim()) {
      setError(t('login.pickFlatFirst'));
      setLoading(false);
      return;
    }

    const result = await loginResident(society.id, flatNumber, id, password);
    if (result.status === 'invalid' || result.status === 'locked') auditLoginFailed('resident', idRaw);
    const resident = await finishResidentLogin(result, t, setError);
    setLoading(false);
    if (resident) enterAsResident(resident);
  };

  const handleUnifiedBiometricLogin = async () => {
    setError('');
    if (loginRole === 'guard') {
      const guardResult = await authenticate('guard');
      if (guardResult) {
        const guard = (await loginWithDeviceKey<GuardLoginRow>('guard', guardResult.key)).row;
        if (!guard?.society_id) {
          void endServerSession();
          setError(t('login.invalidCredentials'));
          return;
        }
        setSocietyId(guard.society_id);
        await loadGuards();
        const withinFence = await checkGeofence(guard.society_id);
        if (!withinFence) {
          setError(t('admin.geofenceBlocked'));
          return;
        }
        const success = await login(guard.guard_id);
        if (success) onGuardLogin();
        return;
      }
      setError(t('biometric.notRegistered'));
      return;
    }

    const residentResult = await authenticate('resident');
    if (!residentResult) {
      setError(t('biometric.notRegistered'));
      return;
    }
    const resident = (await loginWithDeviceKey<ResidentLoginRow>('resident', residentResult.key)).row;
    if (!resident) {
      void endServerSession();
      setError(t('login.invalidCredentials'));
      return;
    }
    setSocietyId(resident.society_id);
    completeBiometricLoginSession({
      userType: 'resident',
      userId: resident.id,
      userName: resident.name,
      flatNumber: resident.flat_number,
      societyId: resident.society_id,
    });
    onResidentLogin({
      id: resident.id,
      name: resident.name,
      phone: resident.phone,
      flatId: resident.flat_id,
      flatNumber: resident.flat_number,
    });
  };

  const showBiometric = bioAvailable && loginRole !== 'admin';

  return (
    <div className="relative flex min-h-screen flex-col items-center justify-center bg-background px-6 pb-36">
      <div className="absolute top-4 right-4 flex items-center gap-2">
        <LanguageToggle />
        <ThemeToggle />
      </div>
      <div className="w-full max-w-sm">
        <div className="flex flex-col items-center mb-6">
          <div className="w-16 h-16 rounded-2xl bg-primary/10 flex items-center justify-center mb-3">
            <Shield className="w-8 h-8 text-primary" />
          </div>
          <h1 className="page-title text-xl text-center">{t('app.name')}</h1>
          <p className="text-muted-foreground text-xs mt-1 text-center">{t('app.subtitle')}</p>
          <p className="text-muted-foreground/80 text-[11px] mt-0.5 text-center">{t('app.tagline')}</p>
        </div>

        {superadminMode ? (
          <div className="mb-4">
            <button
              type="button"
              className="text-xs text-muted-foreground underline mb-3"
              onClick={() => {
                setSuperadminMode(false);
                setError('');
                setIdentifier('');
                setPassword('');
              }}
            >
              {t('login.backToSociety')}
            </button>
            <SuperadminLoginForm variant="embedded" onLogin={onSuperadminLogin} />
          </div>
        ) : (
          <>
            <div className="mb-3 flex flex-col gap-2">
              <label
                htmlFor="login-role"
                className="text-xs font-medium text-muted-foreground uppercase tracking-wider"
              >
                {t('login.roleLabel')}
              </label>
              <select
                id="login-role"
                className="input-field w-full"
                value={loginRole}
                onChange={(e) => {
                  const next = e.target.value as LoginRole;
                  setLoginRole(next);
                  setLoginMode(next === 'admin' ? 'credentials' : 'otp');
                  setIdentifier(next === 'resident' ? rememberedPhone : '');
                  setPassword('');
                  setMyFlats([]);
                  setError('');
                  writeLoginRemember({ role: next });
                }}
              >
                <option value="resident">{t('login.roleResident')}</option>
                <option value="guard">{t('login.roleGuard')}</option>
                <option value="admin">{t('login.roleAdmin')}</option>
              </select>
            </div>

            {loginRole === 'admin' && (
              <p className="text-xs text-muted-foreground text-center mb-3 leading-relaxed">
                {t('login.adminUsePassword')}
              </p>
            )}

            {loginRole === 'guard' && <GuardLoginPreview variant="inline" />}

            <div className="flex gap-1 p-1 bg-muted rounded-xl mb-4">
              <button
                type="button"
                disabled={loginRole === 'admin'}
                onClick={() => {
                  setLoginMode('otp');
                  setMyFlats([]);
                  setError('');
                }}
                className={`flex-1 py-2 px-3 rounded-lg text-xs font-medium transition-all flex items-center justify-center gap-1.5 ${
                  loginMode === 'otp' ? 'bg-primary text-primary-foreground shadow-sm' : 'text-muted-foreground'
                } ${loginRole === 'admin' ? 'opacity-40 pointer-events-none' : ''}`}
              >
                <Phone className="w-3.5 h-3.5" /> OTP Login
              </button>
              <button
                type="button"
                onClick={() => {
                  setLoginMode('credentials');
                  setMyFlats([]);
                  setError('');
                }}
                className={`flex-1 py-2 px-3 rounded-lg text-xs font-medium transition-all flex items-center justify-center gap-1.5 ${
                  loginMode === 'credentials' ? 'bg-primary text-primary-foreground shadow-sm' : 'text-muted-foreground'
                }`}
              >
                <Shield className="w-3.5 h-3.5" /> ID & Password
              </button>
            </div>

            {showBiometric && (
              <button
                type="button"
                onClick={handleUnifiedBiometricLogin}
                disabled={bioLoading}
                className="w-full mb-4 py-3 rounded-xl border-2 border-dashed border-primary/30 bg-primary/5 flex flex-col items-center gap-1 hover:bg-primary/10 transition-colors"
              >
                <Fingerprint className="w-7 h-7 text-primary" />
                <span className="text-xs font-medium text-primary">{t('biometric.loginButton')}</span>
              </button>
            )}

            {needsSociety && (
              <SocietyFinder
                value={society}
                onChange={(next) => {
                  setSociety(next);
                  setFlatNumber('');
                  setError('');
                  writeLoginRemember({ societyId: next?.id, societyName: next?.name, flatNumber: undefined });
                }}
              />
            )}

            {myFlats.length > 0 && (
              <div className="flex flex-col gap-2">
                <p className="text-sm font-medium">{t('login.chooseYourFlat')}</p>
                {myFlats.map((flat) => (
                  <button
                    key={flat.flat_id}
                    type="button"
                    disabled={loading}
                    onClick={() => void enterMyFlat(flat)}
                    className="flex items-center gap-3 rounded-xl border border-border px-3 py-3 text-left hover:bg-muted transition-colors"
                  >
                    <Home className="h-5 w-5 shrink-0 text-primary" aria-hidden />
                    <span>
                      <span className="block text-sm font-semibold">{flat.flat_number}</span>
                      <span className="block text-xs text-muted-foreground">{flat.society_name}</span>
                    </span>
                  </button>
                ))}
              </div>
            )}

            {loginMode === 'otp' && myFlats.length === 0 && (!needsSociety || society) && (
              <OTPLoginFlow
                key={loginRole}
                embedded
                initialPhone={rememberedPhone}
                onPhoneChange={(phone) => {
                  setRememberedPhone(phone);
                  writeLoginRemember({ role: loginRole, phone });
                }}
                onVerified={handleOtpVerified}
                title="Login with OTP"
                subtitle={loginRole === 'resident' ? t('resident.loginSubtitle') : t('login.guardLogin')}
              />
            )}

            {loginMode === 'credentials' && society && (
              <form onSubmit={handleCredentialLogin} className="flex flex-col gap-3">
                {loginRole === 'resident' && (
                  <div>
                    <label
                      htmlFor="login-flat"
                      className="text-xs font-medium text-muted-foreground uppercase tracking-wider mb-1 block"
                    >
                      {t('login.flatLabel')}
                    </label>
                    <input
                      id="login-flat"
                      className="input-field font-mono"
                      placeholder={t('login.flatPlaceholder')}
                      autoComplete="off"
                      value={flatNumber}
                      onChange={(e) => {
                        setFlatNumber(e.target.value);
                        writeLoginRemember({ flatNumber: e.target.value });
                      }}
                    />
                  </div>
                )}
                <div>
                  <label className="text-xs font-medium text-muted-foreground uppercase tracking-wider mb-1 block">
                    {loginRole === 'resident'
                      ? t('common.phone')
                      : loginRole === 'admin'
                        ? t('admin.adminId')
                        : t('login.guardId')}
                  </label>
                  <input
                    className="input-field font-mono"
                    placeholder={
                      loginRole === 'resident'
                        ? t('resident.loginSubtitle')
                        : loginRole === 'admin'
                          ? t('admin.adminId')
                          : t('login.guardIdPlaceholder')
                    }
                    value={identifier}
                    autoComplete={loginRole === 'resident' ? 'tel' : 'username'}
                    onChange={(e) => {
                      const next = e.target.value;
                      setIdentifier(next);
                      if (loginRole === 'resident') {
                        const digits = next.replace(/\D/g, '').slice(0, 10);
                        setRememberedPhone(digits);
                        writeLoginRemember({ role: 'resident', phone: digits });
                      }
                    }}
                  />
                </div>
                <div>
                  <label className="text-xs font-medium text-muted-foreground uppercase tracking-wider mb-1 block">
                    {t('login.password')}
                  </label>
                  <div className="relative">
                    <input
                      className="input-field pr-10"
                      type={showPassword ? 'text' : 'password'}
                      placeholder={t('login.passwordPlaceholder')}
                      value={password}
                      onChange={(e) => setPassword(e.target.value)}
                    />
                    <button
                      type="button"
                      className="absolute right-3 top-1/2 -translate-y-1/2 text-muted-foreground"
                      onClick={() => setShowPassword(!showPassword)}
                    >
                      {showPassword ? <EyeOff className="w-4 h-4" /> : <Eye className="w-4 h-4" />}
                    </button>
                  </div>
                </div>
                <p className="text-[10px] text-muted-foreground text-center">
                  {loginRole === 'resident' ? t('resident.enterBoth') : t('login.enterBoth')}
                </p>
                {loginRole === 'resident' && (
                  <p className="text-[10px] text-muted-foreground/90 text-center leading-snug">
                    {t('login.passwordSameHouseholdFlow')}
                  </p>
                )}
                {error && <p className="text-destructive text-sm text-center">{error}</p>}
                <button type="submit" className="btn-primary mt-1" disabled={loading}>
                  {loading ? t('login.loggingIn') : t('resident.login')}
                </button>
                <button
                  type="button"
                  className="text-xs text-primary text-center mt-1 underline"
                  onClick={() => setShowResetFlow(true)}
                >
                  {t('login.forgotPassword')}
                </button>
              </form>
            )}

            {loginMode === 'otp' && error && <p className="text-destructive text-sm text-center mt-2">{error}</p>}

            <Link
              to="/society-signup"
              className="mt-6 flex w-full items-center justify-center gap-2 rounded-xl border border-primary/40 py-3 text-sm font-semibold text-primary hover:bg-primary/5 transition-colors"
            >
              <Building2 className="h-5 w-5 shrink-0" aria-hidden />
              {t('login.registerNewSociety')}
              <ArrowRight className="h-4 w-4 shrink-0" aria-hidden />
            </Link>
            <p className="mt-2 text-[10px] text-muted-foreground text-center leading-snug px-1">
              {t('login.createSocietyCta')}
            </p>
            {showSuperadminEntry && (
              <button
                type="button"
                className="mt-3 w-full text-[11px] text-muted-foreground text-center underline"
                onClick={() => setSuperadminMode(true)}
              >
                {t('login.superadminPlatform')}
              </button>
            )}
          </>
        )}
      </div>
      <LoginFooter />
      {showResetFlow && society && (
        <div className="fixed inset-0 z-50 bg-background">
          <PasswordResetFlow userType={loginRole} societyId={society.id} onBack={() => setShowResetFlow(false)} />
        </div>
      )}
    </div>
  );
};

export default UnifiedLoginPage;
