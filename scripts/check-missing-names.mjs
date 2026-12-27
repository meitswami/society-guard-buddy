// Fails when code uses a name that was never imported or defined. Vite builds such code without an
// error, and the page then crashes with "ReferenceError: X is not defined" when it opens.
// The project has other type errors too; those do not stop the build.
import { spawnSync } from 'node:child_process';
import { createRequire } from 'node:module';

const MISSING_NAME = /error TS(2304|2552|2503|18004):/;
const tsc = createRequire(import.meta.url).resolve('typescript/bin/tsc');
const run = spawnSync(process.execPath, [tsc, '--noEmit', '-p', 'tsconfig.app.json'], {
  encoding: 'utf8',
  maxBuffer: 64 * 1024 * 1024,
});
if (run.error || run.signal || run.stderr) {
  console.error('The check for missing imports could not run.', run.error ?? run.stderr ?? run.signal);
  process.exit(1);
}

const missing = run.stdout.split('\n').filter((line) => MISSING_NAME.test(line));
if (missing.length) {
  console.error(`Missing imports or definitions:\n${missing.join('\n')}`);
  process.exit(1);
}
