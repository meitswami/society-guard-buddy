import { registerFcmWebUser } from '@/lib/fcmWeb';

/**
 * OneSignal carries only the announcements that the owner sends from the OneSignal dashboard.
 * Every automatic alert (visitors, bills, notices, emergencies) goes through Firebase, so the same
 * alert never arrives twice. See docs/mobile/NOTIFICATIONS.md.
 */
type OneSignalSdk = {
  init(opts: Record<string, unknown>): Promise<void>;
  login(externalId: string): Promise<void>;
  logout(): Promise<void>;
  User: {
    addTags(tags: Record<string, string>): void | Promise<void>;
    PushSubscription: { optIn(): Promise<void> };
  };
};

declare global {
  interface Window {
    OneSignalDeferred?: Array<(OneSignal: OneSignalSdk) => void | Promise<void>>;
  }
}

const ONESIGNAL_SDK = 'https://cdn.onesignal.com/sdks/web/v16/OneSignalSDK.page.js';
// A folder of its own: the site-wide worker (scope `/`) belongs to Firebase and the installed web app.
const WORKER_DIR = 'push/onesignal/';

const appId = () => (import.meta.env.VITE_ONESIGNAL_APP_ID ?? '').trim();

let initialized = false;

/** Queue work for the SDK. Does nothing while no OneSignal app is configured. */
function withOneSignal(fn: (OneSignal: OneSignalSdk) => Promise<void>): void {
  if (typeof window === 'undefined' || !appId()) return;
  window.OneSignalDeferred = window.OneSignalDeferred || [];
  window.OneSignalDeferred.push(async (OneSignal) => {
    try {
      await fn(OneSignal);
    } catch (e) {
      console.warn('[OneSignal]', e);
    }
  });
}

export const initOneSignal = () => {
  if (initialized || typeof document === 'undefined' || !appId()) return;
  initialized = true;
  withOneSignal((OneSignal) =>
    OneSignal.init({
      appId: appId(),
      serviceWorkerPath: `${WORKER_DIR}OneSignalSDKWorker.js`,
      serviceWorkerParam: { scope: `/${WORKER_DIR}` },
    }),
  );
  const s = document.createElement('script');
  s.src = ONESIGNAL_SDK;
  s.defer = true;
  document.head.appendChild(s);
};

/** Register this browser for push after a login: Firebase first, then OneSignal. */
export const registerPushUser = async (opts: {
  userType: 'admin' | 'guard' | 'resident';
  userId: string;
  userName: string;
  flatNumber?: string;
  societyId?: string | null;
}): Promise<void> => {
  // Firebase asks for the notification permission. Waiting for it means people are asked once.
  await registerFcmWebUser({ ...opts, societyId: opts.societyId ?? null });
  withOneSignal(async (OneSignal) => {
    await OneSignal.login(opts.userId);
    // For choosing an audience in the dashboard. No names or phone numbers leave our server.
    await OneSignal.User.addTags({
      user_type: opts.userType,
      ...(opts.societyId ? { society_id: opts.societyId } : {}),
    });
    if (typeof Notification !== 'undefined' && Notification.permission !== 'denied') {
      await OneSignal.User.PushSubscription.optIn();
    }
  });
};

/** After a logout this browser is no longer linked to the person. */
export const unlinkOneSignalUser = () => withOneSignal((OneSignal) => OneSignal.logout());
