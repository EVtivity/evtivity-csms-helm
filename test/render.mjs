// Renders the chart with helm template, for the tests.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { parseAllDocuments } from 'yaml';

export const chart = new URL('..', import.meta.url).pathname;
const key = 'placeholderplaceholderplaceholder12';
export const SECRETS = {
  'secrets.databaseUrl': 'postgres://u:p@db:5432/evtivity',
  'secrets.jwtSecret': key,
  'secrets.settingsEncryptionKey': key,
  'initialAdmin.password': 'PlaceholderPassw0rd!',
  ...Object.fromEntries(['api', 'ocpp', 'ocpi', 'worker', 'css'].map((s) => [`secrets.redisUrls.${s}`, `redis://${s}:p@r:6379`])),
};
export function template(values, dir = chart, flags = []) {
  const args = ['template', 't', dir, '--namespace', 'ns', ...flags];
  for (const [k, v] of Object.entries({ fullnameOverride: 't', ...SECRETS, ...values })) args.push('--set', `${k}=${v}`);
  return spawnSync('helm', args, { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
}
export function render(values, dir = chart, flags = []) {
  const run = template(values, dir, flags);
  assert.equal(run.status, 0, run.stderr);
  return parseAllDocuments(run.stdout).map((d) => d.toJS()).filter((d) => d != null);
}
export const refused = (values, message, flags = []) => {
  const run = template(values, chart, flags);
  assert.notEqual(run.status, 0, JSON.stringify(values));
  assert.match(run.stderr, message);
};
export const ofKind = (docs, kind) => docs.filter((d) => d.kind === kind);
