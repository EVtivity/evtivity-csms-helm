// The mail server of the Grafana alert emails, and recipients the operator sets in Grafana.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { chart, ofKind, refused, render } from './render.mjs';

const on = { 'monitoring.enabled': 'true', 'monitoring.grafana.adminPassword': 'PlaceholderPassw0rd!' };
const smtp = (values) => Object.fromEntries(Object.entries(values).map(([k, v]) => [`monitoring.grafana.smtp.${k}`, v]));
const named = (docs, kind, name) => ofKind(docs, kind).find((d) => d.metadata.name === name);
const grafana = (docs) => named(docs, 'Deployment', 't-grafana').spec.template.spec;
const envOf = (docs) => Object.fromEntries(grafana(docs).containers[0].env.map((e) => [e.name, e.value ?? e.valueFrom]));

test('without a mail server Grafana gets no mail settings', () => {
  const docs = render(on);
  assert.deepEqual(Object.keys(envOf(docs)), ['GF_SECURITY_ADMIN_PASSWORD']);
  assert.deepEqual(Object.keys(named(docs, 'Secret', 't-grafana').data), ['admin-password']);
});

test('the mail server reaches Grafana, its password only through the Secret', () => {
  const docs = render({
    ...on,
    ...smtp({ host: 'smtp.gmail.com', username: 'ops@example.com', password: 'app-password', fromAddress: 'ops@example.com' }),
  });
  assert.deepEqual(envOf(docs), {
    GF_SECURITY_ADMIN_PASSWORD: { secretKeyRef: { name: 't-grafana', key: 'admin-password' } },
    GF_SMTP_ENABLED: 'true',
    GF_SMTP_HOST: 'smtp.gmail.com:587',
    GF_SMTP_FROM_ADDRESS: 'ops@example.com',
    GF_SMTP_FROM_NAME: 'EVtivity Alerts',
    GF_SMTP_USER: 'ops@example.com',
    GF_SMTP_PASSWORD: { secretKeyRef: { name: 't-grafana', key: 'smtp-password' } },
  });
  const secret = named(docs, 'Secret', 't-grafana').data['smtp-password'];
  assert.equal(Buffer.from(secret, 'base64').toString(), 'app-password');
  assert.ok(!JSON.stringify(docs.filter((d) => d.kind !== 'Secret')).includes('app-password'));
});

test('a mail server without a sign-in needs no password', () => {
  const env = envOf(render({ ...on, ...smtp({ host: 'mail.internal', port: '25', fromAddress: 'a@example.com' }) }));
  assert.equal(env.GF_SMTP_HOST, 'mail.internal:25');
  assert.ok(!('GF_SMTP_USER' in env) && !('GF_SMTP_PASSWORD' in env));
});

test('incomplete mail settings are refused', () => {
  refused({ ...on, ...smtp({ host: 'smtp.example.com' }) }, /smtp\.fromAddress is required/);
  refused({ ...on, ...smtp({ host: 'smtp.example.com:587', fromAddress: 'a@example.com' }) }, /must be the host name only/);
  refused({ ...on, ...smtp({ host: 'h.example.com', fromAddress: 'a@example.com', username: 'u' }) }, /must be set together/);
  refused({ ...on, ...smtp({ host: 'h.example.com', fromAddress: 'a@example.com', password: 'p' }) }, /must be set together/);
});

test('the chart installs the alert rules and no recipient', () => {
  assert.deepEqual(Object.keys(named(render(on), 'ConfigMap', 't-grafana-alerting').data), ['rules.yml']);
});

/** Runs the unlock script against a folder, with a stand-in for Grafana that prints `log`. */
function unlock({ database, marker, log = '' }) {
  const root = mkdtempSync(join(tmpdir(), 'unlock-'));
  const at = (...p) => join(root, ...p);
  try {
    for (const dir of ['data', 'tmp']) mkdirSync(at(dir));
    if (database) writeFileSync(at('data/grafana.db'), '');
    if (marker) writeFileSync(at('data/.recipients-unlocked'), '');
    writeFileSync(at('run.sh'), `#!/bin/sh\ncp "$GF_PATHS_PROVISIONING/alerting/unlock.yml" ${at('seen.yml')}\necho "${log}"\n${log ? 'exec sleep 30' : 'exit 1'}\n`);
    chmodSync(at('run.sh'), 0o755);
    const script = readFileSync(join(chart, 'files/grafana-unlock-recipients.sh'), 'utf8')
      .replaceAll('/var/lib/grafana', at('data')).replaceAll('/tmp/unlock', at('tmp/unlock')).replaceAll('/run.sh', at('run.sh'));
    const run = spawnSync('/bin/sh', ['-c', script], { encoding: 'utf8', timeout: 20_000 });
    return {
      status: run.status,
      marked: existsSync(at('data/.recipients-unlocked')),
      seen: existsSync(at('seen.yml')) ? readFileSync(at('seen.yml'), 'utf8') : null,
    };
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

test('the old recipient is removed once, after an upgrade only', () => {
  const fresh = unlock({ database: false });
  assert.deepEqual(fresh, { status: 0, marked: true, seen: null });
  const upgrade = unlock({ database: true, log: 'finished to provision alerting' });
  assert.equal(upgrade.status, 0);
  assert.equal(upgrade.marked, true);
  assert.match(upgrade.seen, /resetPolicies: \[1\]\ndeleteContactPoints:\n {2}- orgId: 1\n {4}uid: email-default/);
  assert.deepEqual(unlock({ database: true, marker: true, log: 'x' }), { status: 0, marked: true, seen: null });
});

test('a failed removal lets Grafana start and is tried again', () => {
  const failed = unlock({ database: true });
  assert.equal(failed.status, 0);
  assert.equal(failed.marked, false);
});
