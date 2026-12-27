import { useState, useCallback } from 'react';
import { supabase } from '@/integrations/supabase/client';

const MAX_BIOMETRIC_CREDENTIALS_PER_USER = 3;

/**
 * What this device remembers per role after a fingerprint was registered. `key` is a secret from
 * the server that stands for the login; it is used only after the fingerprint check passes.
 */
type DeviceCredential = { credentialId: string; userId: string; key: string };

const deviceStoreKey = (userType: string) => `sgb_device_key_${userType}`;

function readDeviceCredential(userType: string): DeviceCredential | null {
  try {
    return JSON.parse(localStorage.getItem(deviceStoreKey(userType)) ?? 'null') as DeviceCredential | null;
  } catch {
    return null;
  }
}

export interface BiometricCredentialSummary {
  id: string;
  createdAt: string;
  shortId: string;
}

function bufferToBase64(buffer: ArrayBuffer): string {
  return btoa(String.fromCharCode(...new Uint8Array(buffer)));
}

function base64ToBuffer(base64: string): ArrayBuffer {
  const binary = atob(base64);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes.buffer;
}

export function useBiometric() {
  const [loading, setLoading] = useState(false);

  const isAvailable = useCallback(async (): Promise<boolean> => {
    if (!window.isSecureContext) return false;
    if (!window.PublicKeyCredential) return false;
    if (typeof navigator.credentials?.create !== 'function') return false;

    let uvpaa = false;
    try {
      uvpaa = await PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable();
    } catch {
      return false;
    }
    if (uvpaa) return true;

    // Android WebView (Capacitor, many Play Store PWAs) and some TWAs often report
    // UVPAA as false even though navigator.credentials.create({ publicKey }) still
    // reaches the system biometric / passkey UI. Offer setup and let register() fail
    // with a toast if the runtime truly cannot do WebAuthn.
    const ua = typeof navigator !== 'undefined' ? navigator.userAgent : '';
    const android = /Android/i.test(ua);
    const webViewHint = /\bwv\b/i.test(ua);
    const capacitor = typeof (window as unknown as { Capacitor?: unknown }).Capacitor !== 'undefined';

    if (capacitor || (android && webViewHint)) return true;

    if (android) {
      const m = ua.match(/Android\s+([\d.]+)/i);
      const major = m ? parseInt(m[1].split('.')[0] ?? '0', 10) : 0;
      if (major >= 10) return true;
    }

    return false;
  }, []);

  const register = useCallback(async (userType: string, userId: string, userName: string): Promise<boolean> => {
    setLoading(true);
    try {
      const challenge = crypto.getRandomValues(new Uint8Array(32));
      const credential = await navigator.credentials.create({
        publicKey: {
          challenge,
          rp: { name: 'Kutumbika', id: window.location.hostname },
          user: {
            id: new TextEncoder().encode(userId),
            name: userName,
            displayName: userName,
          },
          pubKeyCredParams: [{ alg: -7, type: 'public-key' }, { alg: -257, type: 'public-key' }],
          authenticatorSelection: {
            authenticatorAttachment: 'platform',
            userVerification: 'required',
          },
          timeout: 60000,
        },
      }) as PublicKeyCredential;

      if (!credential) return false;

      const response = credential.response as AuthenticatorAttestationResponse;
      const credentialId = bufferToBase64(credential.rawId);
      const publicKey = bufferToBase64(response.attestationObject);

      // Allow multiple devices; keep only latest N credentials per user.
      const { data: existingCreds } = await supabase
        .from('biometric_credentials')
        .select('id, credential_id, created_at')
        .eq('user_type', userType)
        .eq('user_id', userId)
        .order('created_at', { ascending: true });

      const duplicate = existingCreds?.find((c) => c.credential_id === credentialId);
      if (duplicate) return true;

      const existingCount = existingCreds?.length ?? 0;
      if (existingCount >= MAX_BIOMETRIC_CREDENTIALS_PER_USER) {
        const toDeleteCount = existingCount - MAX_BIOMETRIC_CREDENTIALS_PER_USER + 1;
        const idsToDelete = (existingCreds ?? []).slice(0, toDeleteCount).map((c) => c.id);
        if (idsToDelete.length > 0) {
          await supabase.from('biometric_credentials').delete().in('id', idsToDelete);
        }
      }

      const { data: saved, error } = await supabase
        .from('biometric_credentials')
        .insert({ user_type: userType, user_id: userId, credential_id: credentialId, public_key: publicKey })
        .select('id')
        .single();
      if (error || !saved) return false;

      const { data: key } = await supabase.rpc('app_register_device' as never, { p_credential_id: saved.id } as never);
      if (!key) {
        await supabase.from('biometric_credentials').delete().eq('id', saved.id);
        return false;
      }
      const device: DeviceCredential = { credentialId, userId, key: key as unknown as string };
      localStorage.setItem(deviceStoreKey(userType), JSON.stringify(device));
      return true;
    } catch (e) {
      console.error('Biometric registration failed:', e);
      return false;
    } finally {
      setLoading(false);
    }
  }, []);

  const authenticate = useCallback(async (userType: string): Promise<{ userId: string; key: string } | null> => {
    setLoading(true);
    try {
      const device = readDeviceCredential(userType);
      if (!device) return null;

      const challenge = crypto.getRandomValues(new Uint8Array(32));
      const allowCredentials = [{ id: base64ToBuffer(device.credentialId), type: 'public-key' as const }];

      const assertion = await navigator.credentials.get({
        publicKey: {
          challenge,
          allowCredentials,
          userVerification: 'required',
          timeout: 60000,
        },
      }) as PublicKeyCredential;

      if (!assertion) return null;

      return bufferToBase64(assertion.rawId) === device.credentialId
        ? { userId: device.userId, key: device.key }
        : null;
    } catch (e) {
      console.error('Biometric auth failed:', e);
      return null;
    } finally {
      setLoading(false);
    }
  }, []);

  const hasCredential = useCallback(async (userType: string, userId: string): Promise<boolean> => {
    const { data } = await supabase.from('biometric_credentials')
      .select('id').eq('user_type', userType).eq('user_id', userId).limit(1);
    return !!(data && data.length > 0);
  }, []);

  const getCredentialCount = useCallback(async (userType: string, userId: string): Promise<number> => {
    const { count } = await supabase
      .from('biometric_credentials')
      .select('id', { count: 'exact', head: true })
      .eq('user_type', userType)
      .eq('user_id', userId);
    return count ?? 0;
  }, []);

  const listCredentials = useCallback(async (userType: string, userId: string): Promise<BiometricCredentialSummary[]> => {
    const { data } = await supabase
      .from('biometric_credentials')
      .select('id, credential_id, created_at')
      .eq('user_type', userType)
      .eq('user_id', userId)
      .order('created_at', { ascending: false });

    return (data ?? []).map((item) => ({
      id: item.id,
      createdAt: item.created_at,
      shortId: item.credential_id.slice(0, 8),
    }));
  }, []);

  const removeCredential = useCallback(async (credentialRowId: string): Promise<boolean> => {
    const { error } = await supabase.from('biometric_credentials').delete().eq('id', credentialRowId);
    return !error;
  }, []);

  return {
    isAvailable,
    register,
    authenticate,
    hasCredential,
    getCredentialCount,
    listCredentials,
    removeCredential,
    maxCredentialsPerUser: MAX_BIOMETRIC_CREDENTIALS_PER_USER,
    loading,
  };
}
