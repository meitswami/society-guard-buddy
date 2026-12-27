// Makes this server's Storage files match the cloud project's. Run by kutumbika-supabase.sh.
// stdin: one JSON object per line {bucket, name, type, cache}; lines with "have": true are files already here.
// Safe to run again: files are overwritten, and files deleted in the cloud since the last copy are removed here.
import { readFileSync } from 'node:fs';

const { OLD_URL, OLD_KEY, NEW_URL, NEW_KEY } = process.env;
const lines = readFileSync(0, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l));
const id = (f) => `${f.bucket}/${f.name}`;
const files = lines.filter((f) => !f.have);
const wanted = new Set(files.map(id));
const extra = lines.filter((f) => f.have && !wanted.has(id(f)));
const path = (f) => `${encodeURIComponent(f.bucket)}/${f.name.split('/').map(encodeURIComponent).join('/')}`;
const auth = (key) => ({ apikey: key, Authorization: `Bearer ${key}` });

async function check(res, what) {
  if (!res.ok) throw new Error(`${what} ${res.status} ${(await res.text()).slice(0, 200)}`);
  return res;
}

async function copy(f) {
  const res = await check(await fetch(`${OLD_URL}/storage/v1/object/${path(f)}`, { headers: auth(OLD_KEY) }), 'download');
  await check(await fetch(`${NEW_URL}/storage/v1/object/${path(f)}`, {
    method: 'POST',
    headers: {
      ...auth(NEW_KEY),
      'x-upsert': 'true',
      'Content-Type': f.type || 'application/octet-stream',
      'Cache-Control': f.cache || 'max-age=3600',
    },
    body: Buffer.from(await res.arrayBuffer()),
  }), 'upload');
}

for (const f of extra) {
  await check(await fetch(`${NEW_URL}/storage/v1/object/${path(f)}`, { method: 'DELETE', headers: auth(NEW_KEY) }), 'delete');
}

let done = 0;
const failed = [];
async function worker() {
  for (let f; (f = files.shift()); ) {
    for (let attempt = 1; ; attempt++) {
      try {
        await copy(f);
        if (++done % 50 === 0) console.log(`  ${done} files copied`);
        break;
      } catch (e) {
        if (attempt === 3) { failed.push(`${id(f)}: ${e.message}`); break; }
        await new Promise((r) => setTimeout(r, attempt * 1000));
      }
    }
  }
}
await Promise.all([1, 2, 3, 4].map(worker));
console.log(`  ${done} files copied, ${extra.length} old ones removed, ${failed.length} failed`);
for (const f of failed) console.log(`  FAILED ${f}`);
process.exitCode = failed.length ? 1 : 0;
