import { supabase } from '@/integrations/supabase/client';

export type SocietySignupDraft = {
  society_name: string;
  address?: string;
  city?: string;
  state?: string;
  pincode?: string;
  blocks_csv?: string;
  total_floors?: string;
  flats_per_floor?: string;
  flat_series_start?: string;
  flat_series_end?: string;
  contact_person?: string;
  contact_phone: string;
  contact_email?: string;
  referral_code?: string;
  admin_id: string;
  admin_password: string;
};

export type SignupInitResult = {
  signupId: string;
  token: string;
  amountInr: number;
  redirectUrl: string;
  alreadyExists?: boolean;
};

export type SignupPollResult = {
  signupId: string;
  status: string;
  societyName: string;
  order: null | { status: string; merchant_transaction_id: string; amount_inr: number; created_at: string };
  /** Present while the order can still be paid. */
  checkout: null | { sessionId: string; mode: 'sandbox' | 'production' };
};

/** Error whose `code` the signup page can explain: `phone_invalid` or `admin_id_taken`. */
export class SignupError extends Error {
  constructor(readonly code: string) {
    super(code);
  }
}

export async function initSignupOrder(input: SocietySignupDraft): Promise<SignupInitResult> {
  const { data, error } = await supabase.functions.invoke('cashfree-init-order', { body: input });
  if (error) {
    const body = error.context instanceof Response ? await error.context.json().catch(() => null) : null;
    throw body?.code ? new SignupError(body.code) : error;
  }
  return data as SignupInitResult;
}

export async function pollSignupStatus(input: { signupId: string; token: string }): Promise<SignupPollResult> {
  const { data, error } = await supabase.functions.invoke('cashfree-poll-status', { body: input });
  if (error) throw error;
  return data as SignupPollResult;
}

type CashfreeSdk = (options: { mode: string }) => {
  checkout(options: { paymentSessionId: string; redirectTarget: string }): Promise<{ error?: { message?: string } } | undefined>;
};

const SDK_URL = 'https://sdk.cashfree.com/js/v3/cashfree.js';

function loadCashfreeSdk(): Promise<CashfreeSdk> {
  const loaded = () => (window as unknown as { Cashfree?: CashfreeSdk }).Cashfree;
  return new Promise((resolve, reject) => {
    const ready = loaded();
    if (ready) return resolve(ready);
    const script = document.createElement('script');
    script.src = SDK_URL;
    script.onload = () => {
      const sdk = loaded();
      if (sdk) resolve(sdk);
      else reject(new Error('Cashfree SDK did not start'));
    };
    script.onerror = () => {
      script.remove();
      reject(new Error('Cashfree SDK did not load'));
    };
    document.head.appendChild(script);
  });
}

/** Leaves this page for Cashfree's checkout. Cashfree sends the customer back to `/society-signup/status`. */
export async function openCashfreeCheckout(checkout: { sessionId: string; mode: string }): Promise<void> {
  const sdk = await loadCashfreeSdk();
  const result = await sdk({ mode: checkout.mode }).checkout({ paymentSessionId: checkout.sessionId, redirectTarget: '_self' });
  if (result?.error) throw new Error(result.error.message || 'Cashfree checkout failed');
}
