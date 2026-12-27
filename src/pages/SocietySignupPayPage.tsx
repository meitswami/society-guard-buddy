import { useCallback, useEffect, useState } from 'react';
import { Link, useNavigate, useSearchParams } from 'react-router-dom';
import { useLanguage } from '@/i18n/LanguageContext';
import { openCashfreeCheckout, pollSignupStatus } from '@/lib/societySignupClient';

/** Opens Cashfree's checkout for a signup. The mobile app opens this page too, in an in-app browser. */
export default function SocietySignupPayPage() {
  const { t } = useLanguage();
  const navigate = useNavigate();
  const [sp] = useSearchParams();
  const signupId = sp.get('signupId') || '';
  const token = sp.get('token') || '';
  const statusUrl = `/society-signup/status?${new URLSearchParams({ signupId, token })}`;
  const [failed, setFailed] = useState(false);

  const open = useCallback(
    async (isCancelled: () => boolean = () => false) => {
      setFailed(false);
      try {
        const res = await pollSignupStatus({ signupId, token });
        if (isCancelled()) return;
        if (res.checkout) await openCashfreeCheckout(res.checkout);
        else if (res.status === 'pending') throw new Error('No checkout for a pending order');
        else navigate(statusUrl, { replace: true });
      } catch (e) {
        console.error(e);
        if (!isCancelled()) setFailed(true);
      }
    },
    [signupId, token, statusUrl, navigate],
  );

  useEffect(() => {
    let cancelled = false;
    void open(() => cancelled);
    return () => {
      cancelled = true;
    };
  }, [open]);

  return (
    <div className="min-h-screen bg-background px-6 pb-24 flex items-center justify-center">
      <div className="card-section w-full max-w-md p-5 space-y-4">
        <h1 className="page-title text-xl">{failed ? t('signup.errorGeneric') : t('signup.openingPayment')}</h1>
        {/* Also shown while opening: the browser's Back button returns here from Cashfree. */}
        <button type="button" className="btn-primary w-full py-3" onClick={() => void open()}>
          {t('signup.payNow')}
        </button>
        <Link to={statusUrl} className="text-xs text-muted-foreground text-center underline block">
          {t('signup.checkStatus')}
        </Link>
      </div>
    </div>
  );
}
