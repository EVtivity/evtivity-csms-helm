// The values of the stub release (install-stub.mjs), as Helm keeps them: those of the user in the file
// "values", completed by the defaults of this chart, or of v0.1.56 while its "version" says so.
//   node stub-helm-values.mjs get <dir> <helm arguments>
//   node stub-helm-values.mjs upgrade <dir> <helm arguments> <yes when it fails>
// Helm reuses the values of the last good revision, in the file "good" while the newest one failed.
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { parse, stringify } from 'yaml';

const [command, dir, args, fails] = process.argv.slice(2);
const isMap = (v) => v != null && typeof v === 'object' && !Array.isArray(v);
const merge = (base, over) =>
  isMap(base) && isMap(over)
    ? Object.fromEntries([...new Set([...Object.keys(base), ...Object.keys(over)])].map((k) => [k, k in over ? merge(base[k], over[k]) : base[k]]))
    : over;
const sorted = (v) => (isMap(v) ? Object.fromEntries(Object.keys(v).sort().map((k) => [k, sorted(v[k])])) : Array.isArray(v) ? v.map(sorted) : v);
const user = JSON.parse(readFileSync(join(dir, 'values'), 'utf8'));

if (command === 'get') {
  const defaults = parse(readFileSync(new URL('../values.yaml', import.meta.url), 'utf8'));
  if (user.old) {
    // The gateway values of v0.1.56.
    defaults.gatewayAPI = {
      enabled: true, parentRefs: [], annotations: {},
      gateway: { create: true, gatewayClassName: 'istio', annotations: {}, listeners: [{ name: 'http', hostname: '*.evtivity.local', port: 80, protocol: 'HTTP' }] },
      routes: ['csms', 'ocpp', 'portal', 'api', 'ocpi'].map((s) => ({ host: `${s}.evtivity.local`, rules: [{ path: '/', service: s }] })),
    };
  }
  const secrets = { ocpp: { tls: { enabled: true, certSecret: 'evtivity-ocpp-tls' } }, dependencies: { postgresHost: 'evtivity-postgresql', redisHost: 'evtivity-redis-master' } };
  const { old: _, ...own } = user;
  const all = merge(secrets, own);
  const values = sorted(args.includes('--all') ? merge(defaults, all) : all);
  console.log(args.includes('-o yaml') ? stringify(values) : JSON.stringify(values));
} else {
  const failedBefore = readFileSync(join(dir, 'good'), 'utf8').trim();
  const good = failedBefore === 'none' ? user : JSON.parse(failedBefore);
  const { old: _, ...kept } = args.includes('--reset-then-reuse-values') ? good : {};
  let next = kept;
  // Not the passwords: they are no settings of the user.
  for (const file of (args.match(/\S+\.yaml/g) ?? []).filter((f) => !f.endsWith('-secrets.yaml'))) next = merge(next, parse(readFileSync(file, 'utf8')) ?? {});
  writeFileSync(join(dir, 'good'), `${fails === 'yes' ? JSON.stringify(good) : 'none'}\n`);
  writeFileSync(join(dir, 'values'), `${JSON.stringify(next)}\n`);
}
