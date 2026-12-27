import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const order: string[] = [];
vi.mock('@/lib/fcmWeb', () => ({
  registerFcmWebUser: vi.fn(async () => {
    order.push('firebase');
  }),
}));

const sdk = {
  init: vi.fn(async (_opts: Record<string, unknown>) => {}),
  login: vi.fn(async (_id: string) => {}),
  logout: vi.fn(async () => {}),
  User: {
    addTags: vi.fn(async (_tags: Record<string, string>) => {}),
    PushSubscription: { optIn: vi.fn(async () => void order.push('onesignal')) },
  },
};

const resident = { userType: 'resident' as const, userId: 'r1', userName: 'Asha', flatNumber: '101', societyId: 's1' };
const runQueue = async () => {
  for (const fn of window.OneSignalDeferred ?? []) await fn(sdk);
};

describe('onesignal', () => {
  beforeEach(() => {
    vi.resetModules();
    vi.clearAllMocks();
    order.length = 0;
    delete window.OneSignalDeferred;
    document.head.innerHTML = '';
    vi.stubGlobal('Notification', { permission: 'granted' });
  });
  afterEach(() => {
    vi.unstubAllEnvs();
    vi.unstubAllGlobals();
  });

  it('loads nothing without an App ID, and Firebase still registers', async () => {
    vi.stubEnv('VITE_ONESIGNAL_APP_ID', '');
    const m = await import('./onesignal');
    m.initOneSignal();
    await m.registerPushUser(resident);
    m.unlinkOneSignalUser();
    expect(document.querySelector('script')).toBeNull();
    expect(window.OneSignalDeferred).toBeUndefined();
    expect(order).toEqual(['firebase']);
  });

  it('keeps its worker out of the Firebase scope and sends no personal data', async () => {
    vi.stubEnv('VITE_ONESIGNAL_APP_ID', 'app-1');
    const m = await import('./onesignal');
    m.initOneSignal();
    await m.registerPushUser(resident);
    await runQueue();
    expect(sdk.init.mock.calls[0][0]).toMatchObject({
      appId: 'app-1',
      serviceWorkerPath: 'push/onesignal/OneSignalSDKWorker.js',
      serviceWorkerParam: { scope: '/push/onesignal/' },
    });
    expect(sdk.login).toHaveBeenCalledWith('r1');
    expect(sdk.User.addTags).toHaveBeenCalledWith({ user_type: 'resident', society_id: 's1' });
    expect(order).toEqual(['firebase', 'onesignal']);
  });

  it('does not ask again when notifications are blocked', async () => {
    vi.stubEnv('VITE_ONESIGNAL_APP_ID', 'app-1');
    vi.stubGlobal('Notification', { permission: 'denied' });
    const m = await import('./onesignal');
    await m.registerPushUser(resident);
    await runQueue();
    expect(sdk.User.PushSubscription.optIn).not.toHaveBeenCalled();
  });
});
