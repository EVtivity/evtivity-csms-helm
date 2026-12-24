// api.env.recaptchaDisabled is the way back in when reCAPTCHA refuses every sign-in.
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
];

/** The value the API reads, and its pod template annotations (a change restarts the pods). */
function api(...values) {
  const args = [...base, ...values].flatMap((v) => ['--set', v]);
  const docs = parseAllDocuments(
    execFileSync('helm', ['template', 't', chart, ...args], { encoding: 'utf8', maxBuffer: 64 << 20 }),
  ).map((d) => d.toJS());
  const pod = docs.find((d) => d?.kind === 'Deployment' && d.metadata.name.endsWith('-api')).spec.template;
  const refs = pod.spec.containers[0].envFrom.map((e) => e.configMapRef?.name);
  const map = docs.find((d) => d?.kind === 'ConfigMap' && refs.includes(d.metadata.name));
  return { value: map.data.RECAPTCHA_DISABLED, annotations: JSON.stringify(pod.metadata.annotations) };
}

test('reCAPTCHA follows the settings by default', () => {
  assert.equal(api().value, undefined);
});

test('recaptchaDisabled reaches the API and restarts its pods', () => {
  const off = api('api.env.recaptchaDisabled=true');
  assert.equal(off.value, 'true');
  assert.notEqual(off.annotations, api().annotations);
});
