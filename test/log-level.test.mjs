// Each service must run at the log level its option names: the services read LOG_LEVEL only.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { parseAllDocuments } from 'yaml';

const chart = join(dirname(fileURLToPath(import.meta.url)), '..');
const base = [
  'secrets.databaseUrl=postgres://u:p@db:5432/evtivity',
  ...['api', 'ocpp', 'ocpi', 'worker', 'css'].map((s) => `secrets.redisUrls.${s}=redis://${s}:p@r:6379`),
  'secrets.jwtSecret=placeholderplaceholderplaceholder12',
  'secrets.settingsEncryptionKey=placeholderplaceholderplaceholder12',
  'initialAdmin.password=PlaceholderPassw0rd!',
  'ocpi.enabled=true',
];

/** The LOG_LEVEL each service's container ends up with: its own env wins over the ConfigMap. */
function levels(...values) {
  const args = [...base, ...values].flatMap((v) => ['--set', v]);
  const docs = parseAllDocuments(
    execFileSync('helm', ['template', 't', chart, ...args], { encoding: 'utf8', maxBuffer: 64 << 20 }),
  ).map((d) => d.toJS());
  const configMaps = new Map(docs.filter((d) => d?.kind === 'ConfigMap').map((d) => [d.metadata.name, d.data]));
  return Object.fromEntries(
    ['api', 'worker', 'ocpp', 'ocpi'].map((service) => {
      const pod = docs.find((d) => d?.kind === 'Deployment' && d.metadata.name.endsWith(`-${service}`));
      const container = pod.spec.template.spec.containers[0];
      const shared = (container.envFrom ?? []).map((e) => configMaps.get(e.configMapRef?.name)?.LOG_LEVEL);
      return [service, container.env?.find((e) => e.name === 'LOG_LEVEL')?.value ?? shared.find(Boolean)];
    }),
  );
}

test('every service follows api.env.logLevel by default', () => {
  assert.deepEqual(levels(), { api: 'info', worker: 'info', ocpp: 'info', ocpi: 'info' });
  assert.deepEqual(levels('api.env.logLevel=warn'), { api: 'warn', worker: 'warn', ocpp: 'warn', ocpi: 'warn' });
});

test('the OCPP and OCPI servers can have their own level', () => {
  assert.deepEqual(levels('ocpp.env.logLevel=debug', 'ocpi.env.logLevel=error'), {
    api: 'info',
    worker: 'info',
    ocpp: 'debug',
    ocpi: 'error',
  });
});
