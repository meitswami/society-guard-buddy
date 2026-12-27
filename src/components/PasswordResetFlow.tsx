import { useState } from 'react';
import { supabase } from '@/integrations/supabase/client';
import { Mail, ArrowLeft, Phone, CheckCircle2 } from 'lucide-react';
import { toast } from 'sonner';

interface Props {
  userType: 'admin' | 'resident' | 'guard';
  societyId: string;
  onBack: () => void;
}

/** Asks the society's admin to set a new password. The answer never reveals whether an account exists. */
const PasswordResetFlow = ({ userType, societyId, onBack }: Props) => {
  const [step, setStep] = useState<'input' | 'done'>('input');
  const [method, setMethod] = useState<'email' | 'phone'>('phone');
  const [identifier, setIdentifier] = useState('');
  const [loading, setLoading] = useState(false);

  const requestReset = async () => {
    if (!identifier) { toast.error('Enter your ' + (method === 'email' ? 'email' : 'phone number or ID')); return; }
    setLoading(true);
    const { error } = await supabase.rpc('app_request_password_reset' as never, {
      p_society_id: societyId,
      p_kind: userType,
      p_identifier: identifier,
    } as never);
    setLoading(false);
    if (error) {
      console.error('[app_request_password_reset]', error.message);
      toast.error('Could not send the request. Check your connection and try again.');
      return;
    }
    setStep('done');
  };

  return (
    <div className="min-h-screen flex flex-col items-center justify-center px-6 bg-background">
      <div className="w-full max-w-sm">
        <button onClick={onBack} className="flex items-center gap-1 text-sm text-muted-foreground mb-6">
          <ArrowLeft className="w-4 h-4" /> Back to Login
        </button>

        <div className="flex flex-col items-center mb-8">
          <div className="w-16 h-16 rounded-2xl bg-primary/10 flex items-center justify-center mb-4">
            {step === 'input' ? <Mail className="w-8 h-8 text-primary" /> : <CheckCircle2 className="w-8 h-8 text-primary" />}
          </div>
          <h1 className="text-xl font-bold">{step === 'input' ? 'Reset Password' : 'Request Sent'}</h1>
          <p className="text-sm text-muted-foreground mt-1 text-center">
            {step === 'input'
              ? 'Your society admin will set a new password for you'
              : 'If this account exists, your society admin has been asked to set a new password. Contact them to get it.'}
          </p>
        </div>

        {step === 'input' && (
          <div className="flex flex-col gap-4">
            {/* Method toggle */}
            <div className="flex gap-2">
              <button onClick={() => { setMethod('phone'); setIdentifier(''); }}
                className={`flex-1 py-2 rounded-lg text-xs font-medium flex items-center justify-center gap-1.5 ${method === 'phone' ? 'bg-primary text-primary-foreground' : 'bg-secondary text-secondary-foreground'}`}>
                <Phone className="w-3.5 h-3.5" />{' '}
                {userType === 'admin' ? 'Admin ID' : userType === 'guard' ? 'Guard ID / Phone' : 'Phone'}
              </button>
              <button onClick={() => { setMethod('email'); setIdentifier(''); }}
                className={`flex-1 py-2 rounded-lg text-xs font-medium flex items-center justify-center gap-1.5 ${method === 'email' ? 'bg-primary text-primary-foreground' : 'bg-secondary text-secondary-foreground'}`}>
                <Mail className="w-3.5 h-3.5" /> Email
              </button>
            </div>

            <input className="input-field" type={method === 'email' ? 'email' : 'text'}
              placeholder={
                method === 'email'
                  ? 'Email address'
                  : userType === 'admin'
                    ? 'Admin ID'
                    : userType === 'guard'
                      ? 'Guard ID or 10-digit phone'
                      : '10-digit phone number'
              }
              value={identifier}
              onChange={(e) => {
                const v = e.target.value;
                if (method === 'phone' && userType === 'resident') {
                  setIdentifier(v.replace(/\D/g, '').slice(0, 10));
                } else if (method === 'phone' && userType === 'guard') {
                  if (/^\d*$/.test(v)) setIdentifier(v.slice(0, 10));
                  else setIdentifier(v.toUpperCase());
                } else {
                  setIdentifier(v);
                }
              }}
              maxLength={method === 'phone' && userType === 'resident' ? 10 : undefined}
            />
            <button onClick={requestReset} className="btn-primary" disabled={loading}>
              {loading ? 'Sending...' : 'Ask Admin for a New Password'}
            </button>
          </div>
        )}

        {step === 'done' && (
          <button onClick={onBack} className="btn-primary w-full">Back to Login</button>
        )}
      </div>
    </div>
  );
};

export default PasswordResetFlow;
