import { createHmac } from 'node:crypto';
import { describe, expect, it } from 'vitest';
import { cashfreeConfig, indianMobile, verifyCashfreeSignature } from '../../supabase/functions/_shared/cashfree';

const config = (vars: Record<string, string>) => cashfreeConfig((name) => vars[name]);

describe('cashfree', () => {
  it('uses the sandbox for test keys and production for live keys', () => {
    expect(config({ CASHFREE_APP_ID: 'TEST123', CASHFREE_SECRET_KEY: 'cfsk_ma_test_x' })).toMatchObject({
      mode: 'sandbox',
      apiBase: 'https://sandbox.cashfree.com/pg',
    });
    expect(config({ CASHFREE_APP_ID: '123', CASHFREE_SECRET_KEY: 'cfsk_ma_prod_x' })).toMatchObject({
      mode: 'production',
      apiBase: 'https://api.cashfree.com/pg',
    });
    expect(() => config({ CASHFREE_APP_ID: '123' })).toThrow('not configured');
  });

  it('accepts only the signature of the exact body and timestamp', async () => {
    const body = '{"data":{"order":{"order_amount":8500.00}}}';
    const signature = createHmac('sha256', 'secret').update(`1785401067911${body}`).digest('base64');
    expect(await verifyCashfreeSignature(body, '1785401067911', signature, 'secret')).toBe(true);
    expect(await verifyCashfreeSignature(body.replace('8500', '1'), '1785401067911', signature, 'secret')).toBe(false);
    expect(await verifyCashfreeSignature(body, '1785401067912', signature, 'secret')).toBe(false);
    expect(await verifyCashfreeSignature(body, '1785401067911', signature, 'other')).toBe(false);
    expect(await verifyCashfreeSignature(body, '1785401067911', 'not base64!', 'secret')).toBe(false);
    expect(await verifyCashfreeSignature(body, '1785401067911', '', 'secret')).toBe(false);
  });

  it('reduces phone numbers to 10 digits', () => {
    expect(indianMobile('+91 98765 43210')).toBe('9876543210');
    expect(indianMobile('09876543210')).toBe('9876543210');
    expect(indianMobile('9876543210')).toBe('9876543210');
    expect(indianMobile('12345')).toBeNull();
    expect(indianMobile('0141 2345678')).toBeNull();
  });
});
