#!/usr/bin/env node
// Checks a rendered Helm chart (helm template output on stdin) against the chart's
// deployment security rules. Prints one line per check and exits 1 when one fails.
// Needs the yaml package (npm ci in the chart repo).
//
// Usage: helm template t <chart> <values> | node scripts/render-checks.mjs [--expect-css]
//   Secrets: no pod reads the whole chart Secret (envFrom secretRef), no pod names
//            another service's REDIS_URL_<SERVICE> key, css renders only on request.
//   Pods:    every pod runs non-root with RuntimeDefault seccomp, and every
//            container drops all capabilities, refuses privilege escalation and
//            has a read-only root filesystem.
//   Tokens:  every pod sets automountServiceAccountToken, true only with a chart
//            ServiceAccount, and every chart ServiceAccount defaults it to false.
//   Headers: the CSMS and portal nginx configs send the security headers in every
//            location that serves the app, and allow fonts and styles from the own
//            origin only.
import { parseAllDocuments } from 'yaml';

const expectCss = process.argv.includes('--expect-css');
const input = await new Promise((resolve) => {
  let data = '';
  process.stdin.setEncoding('utf8');
  process.stdin.on('data', (chunk) => (data += chunk));
  process.stdin.on('end', () => resolve(data));
});
const docs = parseAllDocuments(input)
  .map((d) => d.toJS())
  .filter((d) => d != null && typeof d === 'object');

let failed = 0;
function check(name, problems) {
  if (problems.length === 0) {
    console.log(`ok: ${name}`);
  } else {
    failed += 1;
    console.log(`FAIL: ${name}: ${problems.slice(0, 5).join('; ')}`);
  }
}

/** Every pod template: [kind/name, podSpec]. */
function pods() {
  const out = [];
  for (const d of docs) {
    const id = `${d.kind}/${d.metadata?.name}`;
    if (['Deployment', 'StatefulSet', 'DaemonSet', 'Job'].includes(d.kind)) {
      out.push([id, d.spec?.template?.spec ?? {}]);
    } else if (d.kind === 'CronJob') {
      out.push([id, d.spec?.jobTemplate?.spec?.template?.spec ?? {}]);
    } else if (d.kind === 'Pod') {
      out.push([id, d.spec ?? {}]);
    }
  }
  return out;
}

const chartSecret = docs.find(
  (d) => d.kind === 'Secret' && /-secrets$/.test(d.metadata?.name ?? ''),
)?.metadata?.name;

// Secrets: each pod reads only its own keys.
{
  const problems = [];
  for (const [id, spec] of pods()) {
    for (const c of [...(spec.initContainers ?? []), ...(spec.containers ?? [])]) {
      for (const from of c.envFrom ?? []) {
        if (from.secretRef != null && from.secretRef.name === chartSecret) {
          problems.push(`${id}/${c.name} loads the whole Secret ${chartSecret}`);
        }
      }
      const redis = (c.env ?? []).filter((e) => e.name === 'REDIS_URL');
      for (const e of c.env ?? []) {
        if (/^REDIS_URL_[A-Z]+$/.test(e.name)) problems.push(`${id}/${c.name} has ${e.name}`);
      }
      for (const e of redis) {
        const key = e.valueFrom?.secretKeyRef?.key ?? '';
        const service = key.replace(/^REDIS_URL_/, '').toLowerCase();
        if (key !== '' && !id.endsWith(`-${service}`)) {
          problems.push(`${id}/${c.name} reads ${key}`);
        }
      }
    }
  }
  check('each pod reads only its own secret keys', problems);
  const css = docs.some((d) => d.kind === 'Deployment' && /-css$/.test(d.metadata?.name ?? ''));
  check(
    expectCss ? 'css renders when enabled' : 'css is off by default',
    css === expectCss ? [] : [css ? 'css Deployment rendered' : 'no css Deployment'],
  );
}

// Pods: non-root, read-only root filesystem, no capabilities.
{
  const problems = [];
  for (const [id, spec] of pods()) {
    const psc = spec.securityContext ?? {};
    if (psc.runAsNonRoot !== true) problems.push(`${id} without runAsNonRoot`);
    if (psc.seccompProfile?.type !== 'RuntimeDefault')
      problems.push(`${id} without RuntimeDefault`);
    for (const c of [...(spec.initContainers ?? []), ...(spec.containers ?? [])]) {
      const sc = c.securityContext ?? {};
      if (sc.allowPrivilegeEscalation !== false) problems.push(`${id}/${c.name} may escalate`);
      if (sc.readOnlyRootFilesystem !== true) problems.push(`${id}/${c.name} writable root`);
      if (!(sc.capabilities?.drop ?? []).includes('ALL'))
        problems.push(`${id}/${c.name} keeps caps`);
      if (sc.runAsUser === 0 || (sc.runAsUser == null && psc.runAsUser == null)) {
        problems.push(`${id}/${c.name} without a non-root runAsUser`);
      }
    }
  }
  check('every workload runs non-root with a read-only root filesystem', problems);
}

// Service account tokens: every pod states automountServiceAccountToken. Only a pod that
// runs as a ServiceAccount of the chart (one with RBAC for the Kubernetes API) may mount
// the token; every chart ServiceAccount turns the default off.
{
  const problems = [];
  const chartAccounts = new Set(
    docs.filter((d) => d.kind === 'ServiceAccount').map((d) => d.metadata?.name),
  );
  for (const d of docs) {
    if (d.kind === 'ServiceAccount' && d.automountServiceAccountToken !== false) {
      problems.push(`ServiceAccount/${d.metadata?.name} mounts its token by default`);
    }
  }
  for (const [id, spec] of pods()) {
    const mount = spec.automountServiceAccountToken;
    if (mount === false) continue;
    if (mount !== true) {
      problems.push(`${id} without automountServiceAccountToken`);
    } else if (!chartAccounts.has(spec.serviceAccountName)) {
      problems.push(`${id} mounts the token of ${spec.serviceAccountName ?? 'default'}`);
    }
  }
  check('only pods that call the Kubernetes API mount a service account token', problems);
}

/**
 * Every `location` block of an nginx config, nested ones included, with its own directives:
 * the text between its braces without the nested blocks (`types { }`, an inner location).
 */
function nginxLocations(conf) {
  const out = [];
  const re = /location\s+([^{;]+)\{/g;
  let m;
  while ((m = re.exec(conf)) != null) {
    const open = m.index + m[0].length;
    let depth = 1;
    let i = open;
    let own = '';
    let nestedStart = -1;
    for (; i < conf.length && depth > 0; i++) {
      const c = conf[i];
      if (c === '{') {
        if (depth === 1) nestedStart = i;
        depth++;
      } else if (c === '}') {
        depth--;
        if (depth === 1) {
          // Drop the nested block and its header line (from the line start before the brace).
          const lineStart = own.lastIndexOf('\n') + 1;
          own = own.slice(0, lineStart);
          nestedStart = -1;
          continue;
        }
        if (depth === 0) break;
      }
      if (depth === 1 && nestedStart === -1) own += c;
    }
    out.push({ path: m[1].trim(), body: own });
  }
  return out;
}

// Headers: the CSMS and portal nginx security headers.
{
  const problems = [];
  for (const app of ['csms', 'portal']) {
    const cm = docs.find(
      (d) => d.kind === 'ConfigMap' && d.metadata?.name?.endsWith(`-${app}-nginx`),
    );
    const conf = cm?.data?.['default.conf'];
    if (conf == null) {
      problems.push(`${app}: no nginx ConfigMap`);
      continue;
    }
    const served = nginxLocations(conf).filter((l) => !/^(=\s*)?\/health$/.test(l.path));
    if (app === 'csms') {
      // The stock mime.types has no .mjs entry: the pdf.js worker of the invoice preview must
      // go out as JavaScript, or the browser refuses it.
      const mjs = served.find((l) => l.path === '~ \\.mjs$');
      if (mjs?.body.includes('default_type application/javascript;') !== true) {
        problems.push('csms: no /assets/ location that serves .mjs as application/javascript');
      }
    }
    // Google Analytics: the frame of its script has an origin of its own and reaches the
    // measurement hosts only.
    const frame = served.find((l) => l.path === '= /analytics-frame.html')?.body ?? '';
    for (const part of [
      'sandbox allow-scripts;',
      "frame-ancestors 'self'",
      'connect-src https://*.google-analytics.com https://*.analytics.google.com;',
      'Referrer-Policy "no-referrer" always;',
    ]) {
      if (!frame.includes(part)) problems.push(`${app}: analytics frame without ${part}`);
    }
    for (const l of served) {
      if (l.path === '= /analytics-frame.html') continue;
      const body = l.body;
      const where = `${app} location ${l.path}`;
      if (!/Content-Security-Policy "[^"]*frame-ancestors 'none'[^"]*" always;/.test(body)) {
        problems.push(`${where}: no CSP with frame-ancestors 'none'`);
      }
      // Google's script runs in the analytics frame only.
      if (body.includes('googletagmanager')) problems.push(`${where}: allows Google Tag Manager`);
      for (const header of [
        'X-Frame-Options "DENY" always;',
        'X-Content-Type-Options "nosniff" always;',
        'Referrer-Policy "strict-origin-when-cross-origin" always;',
        'Strict-Transport-Security "max-age=',
      ]) {
        if (!body.includes(header)) problems.push(`${where}: no ${header.split(' ')[0]}`);
      }
      if (app === 'portal') {
        const scriptSrc = /script-src ([^;]*);/.exec(body)?.[1] ?? '';
        if (scriptSrc.includes("'unsafe-inline'")) problems.push(`${where}: unsafe-inline script`);
      }
      // The UI font is bundled, so no font CDN is allowed.
      const fontSrc = /font-src ([^;"]*)[;"]/.exec(body)?.[1]?.trim();
      if (fontSrc !== "'self'") problems.push(`${where}: font-src is not 'self' only`);
      const styleSrc = /style-src ([^;"]*)[;"]/.exec(body)?.[1]?.trim() ?? '';
      if (styleSrc !== "'self' 'unsafe-inline'") {
        problems.push(`${where}: style-src allows another origin`);
      }
    }
  }
  check('CSMS and portal pages send the security headers', problems);
}

process.exit(failed > 0 ? 1 : 0);
