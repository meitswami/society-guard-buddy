/** The `kiosk-assistant` Edge Function, with Deno and Cloudflare replaced by stubs. */
import { afterEach, beforeAll, describe, expect, it, vi } from 'vitest';

const env: Record<string, string> = { CLOUDFLARE_ACCOUNT_ID: 'acc', CLOUDFLARE_AI_TOKEN: 'tok' };
let handler: (req: Request) => Promise<Response>;

const ask = async (body: unknown) => {
  const res = await handler(new Request('http://kiosk', { method: 'POST', body: JSON.stringify(body) }));
  return { status: res.status, body: await res.json() };
};
const cloudflare = (...replies: [number, unknown][]) => {
  const mock = vi.fn(async (_url: string, _init: RequestInit) => {
    const [status, result] = replies.shift()!;
    return new Response(JSON.stringify({ result }), { status });
  });
  vi.stubGlobal('fetch', mock);
  return mock;
};
const name = { field: 'name', transcripts: ['मेरा नाम राहुल शर्मा है'], lang: 'hi' };

beforeAll(async () => {
  vi.stubGlobal('Deno', { env: { get: (k: string) => env[k] }, serve: (h: typeof handler) => { handler = h; } });
  // jsdom has no AbortSignal.timeout.
  vi.stubGlobal('AbortSignal', { timeout: () => new AbortController().signal });
  vi.spyOn(console, 'error').mockImplementation(() => {});
  const path = '../../../supabase/functions/kiosk-assistant/index.ts';
  await import(/* @vite-ignore */ path);
});
afterEach(() => { vi.stubGlobal('fetch', undefined); });

describe('kiosk-assistant', () => {
  it('returns the detail the model read', async () => {
    const mock = cloudflare([200, { response: { found: true, value: ' Rahul Sharma ' } }]);
    expect(await ask(name)).toEqual({ status: 200, body: { found: true, value: 'Rahul Sharma' } });
    const [url, init] = mock.mock.calls[0];
    expect(url).toBe('https://api.cloudflare.com/client/v4/accounts/acc/ai/run/@cf/meta/llama-3.3-70b-instruct-fp8-fast');
    expect((init.headers as Record<string, string>).Authorization).toBe('Bearer tok');
    expect(String(init.body)).toContain('राहुल शर्मा');
  });

  it('uses the second model when the first is retired, and reads its text reply', async () => {
    const mock = cloudflare(
      [410, null],
      [200, { choices: [{ message: { content: '```json\n{"found": true, "value": "Rahul Sharma"}\n```' } }] }],
    );
    expect((await ask(name)).body).toEqual({ found: true, value: 'Rahul Sharma' });
    expect(mock).toHaveBeenCalledTimes(2);
  });

  it('does not retry when the daily allowance is used up or the token is wrong', async () => {
    const limited = cloudflare([429, null]);
    expect((await ask(name)).status).toBe(429);
    expect(limited).toHaveBeenCalledTimes(1);
    cloudflare([401, null]);
    expect(await ask(name)).toEqual({ status: 502, body: { error: 'upstream 401' } });
  });

  it('never returns a name that is not in Roman letters', async () => {
    cloudflare([200, { response: { found: true, value: 'राहुल शर्मा' } }]);
    expect((await ask(name)).body).toEqual({ found: false, value: '' });
  });

  it('reports nothing found when no model replies with JSON', async () => {
    cloudflare([200, { response: 'sorry' }], [200, { choices: [] }]);
    expect(await ask(name)).toEqual({ status: 200, body: { found: false, value: '' } });
  });
});
