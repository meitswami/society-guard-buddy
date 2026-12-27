// Saves the cloud project's Storage files as ordinary files under /out/<bucket>/<name>. Run by kutumbika-supabase.sh.
// stdin: one JSON object per line {bucket, name, size}.
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, resolve, sep } from 'node:path';

const { OLD_URL, OLD_KEY } = process.env;
const files = readFileSync(0, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l));
const path = (f) => `${encodeURIComponent(f.bucket)}/${f.name.split('/').map(encodeURIComponent).join('/')}`;

async function save(f) {
  const target = resolve('/out', f.bucket, f.name);
  if (!target.startsWith(`/out${sep}`)) throw new Error('unexpected file name');
  const res = await fetch(`${OLD_URL}/storage/v1/object/${path(f)}`, {
    headers: { apikey: OLD_KEY, Authorization: `Bearer ${OLD_KEY}` },
  });
  if (!res.ok) throw new Error(`${res.status} ${(await res.text()).slice(0, 200)}`);
  const data = Buffer.from(await res.arrayBuffer());
  if (f.size != null && data.length !== Number(f.size)) throw new Error(`${data.length} bytes instead of ${f.size}`);
  mkdirSync(dirname(target), { recursive: true });
  writeFileSync(target, data);
}

let failed = 0;
for (const f of files) {
  for (let attempt = 1; ; attempt++) {
    try {
      await save(f);
      break;
    } catch (e) {
      if (attempt === 3) {
        failed++;
        console.log(`  FAILED ${f.bucket}/${f.name}: ${e.message}`);
        break;
      }
      await new Promise((r) => setTimeout(r, attempt * 1000));
    }
  }
}
console.log(`  ${files.length - failed} files saved, ${failed} failed`);
process.exitCode = failed ? 1 : 0;
