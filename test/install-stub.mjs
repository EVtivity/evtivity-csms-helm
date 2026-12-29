// Runs scripts/install.sh with stub helm and kubectl commands that hold the state of a cluster. The
// tests are in install-*.test.mjs.
import { spawn, spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after } from 'node:test';

export const script = new URL('../scripts/install.sh', import.meta.url).pathname;
const helmValues = new URL('stub-helm-values.mjs', import.meta.url).pathname;
// Commands that change the cluster.
export const CHANGES = /install|apply|create/;
export const dirs = [];
after(() => dirs.forEach((dir) => rmSync(dir, { recursive: true, force: true })));

// The questions with an answer of their own test are answered here; undefined asks them.
const ANSWERED = { KEEP_SETTINGS: 'false', DOMAIN: 'evtivity.local', ENCRYPT_TRAFFIC: 'false', NETWORK_POLICY: 'false' };
export const ASKED = { ENCRYPT_TRAFFIC: undefined, NETWORK_POLICY: undefined };
export const AMBIENT_ISTIO = { STUB_ISTIOD: 'deployment/istiod', STUB_AMBIENT_ENV: 'true', STUB_CNI: 'x', STUB_ZTUNNEL: 'x' };

/**
 * What the stub cluster holds, one file per entry. "values" are the values of the user as JSON, which
 * the real defaults of the chart complete, or "none" for the short list of the stub.
 * "good" are those of the last good revision while the newest one failed. The stub helm changes it as the real one would,
 * so a test can stop a run halfway and start the next one on the result.
 */
export const RUNNING = { history: 'deployed', clientCa: '"clientCa":true,', mesh: 'none', mode: 'none', stored: 'none', policies: 'false', rotation: 'false', postgresql: 'none', redis: 'none', memory: '192Mi', tls: 'false', listener: 'HTTP', oldpods: '0', scheme: 'redis', options: '', secret: 'evtivity-secrets', gateway: 'true', certificate: 'evtivity-ocpp-tls', values: 'none', good: 'none' };
export const FRESH = { ...RUNNING, history: 'none', memory: 'none' };
export const ENCRYPTED = { ...RUNNING, mesh: 'ambient', mode: 'STRICT', stored: 'ambient', postgresql: 'ambient', redis: 'ambient', memory: '768Mi' };

const STUB = `#!/bin/sh
tool=$(basename "$0")
echo "$tool $*" >> "$STUB_DIR/calls"
# The values files with passwords, one copy per "helm upgrade", and who may read them.
case "$tool $1" in "helm upgrade")
  n=$(grep -c '^helm upgrade ' "$STUB_DIR/calls")
  for arg in "$@"; do case "$arg" in */*-secrets.yaml | */redis-acl.yaml)
    cat "$arg" >> "$STUB_DIR/secrets-$n"
    echo "$arg $(ls -ln "$arg" | cut -c1-10) $(ls -ldn "$(dirname "$arg")" | cut -c1-10)" >> "$STUB_DIR/secret-files" ;;
  esac; done ;;
esac
has() { cat "$STUB_DIR/$1"; }
installed() { [ "$(has history)" != none ]; }
if [ "$tool $*" = "$STUB_UNREADABLE" ]; then echo "the cluster said no" >&2; exit 1; fi
case "$tool $*" in
  *"$STUB_FAIL"*) echo "the cluster said no"; exit 1 ;;
  "kubectl get --raw /version") printf '{\\n  "major": "1",\\n  "minor": "%s"\\n}' "\${STUB_KUBERNETES:-35}" ;;
  "kubectl get namespace"*) ! installed || echo namespace ;;
  "kubectl get crd certificates.cert-manager.io"*) echo "\${STUB_CERT_MANAGER-crd}" ;;
  "kubectl get crd"*) echo crd ;;
  "kubectl get gateways.gateway"*spec*) echo "$STUB_PROTOCOLS" ;;
  "kubectl get secret evtivity-ocpp-tls evtivity-css-tls evtivity-redis-tls"*)
    ! installed || printf 'secret/evtivity-ocpp-tls\\nsecret/evtivity-css-tls\\nsecret/evtivity-redis-tls\\n' ;;
  "kubectl get secret evtivity-ocpp-tls --namespace"*) printf '%s' "$STUB_CERTIFICATE" ;;
  "kubectl get secret $STUB_TLS_SECRET --namespace"*"jsonpath={.data}"*)
    [ -z "$STUB_TLS_CRT" ] || printf '{"tls.crt":"%s","tls.key":"%s"}' "$STUB_TLS_CRT" "$STUB_TLS_KEY" ;;
  "kubectl get secret $STUB_TLS_SECRET --namespace"*"-o name"*) [ -z "$STUB_TLS_CRT" ] || echo secret ;;
  "kubectl get secret $STUB_TLS_SECRET --namespace"*tls*crt*) printf '%s' "$STUB_TLS_CRT" ;;
  "kubectl get clusterissuer.cert-manager.io letsencrypt "* | "kubectl get issuer.cert-manager.io letsencrypt "*) echo issuer ;;
  "kubectl get certificates.cert-manager.io"*"-o name"*) echo "$STUB_REQUESTED" ;;
  "kubectl wait --for=condition=Ready certificate"*) [ -z "$STUB_PENDING" ] || exit 1 ;;
  "kubectl get pods --namespace evtivity -l gateway.networking"*) printf '%s' "$STUB_GATEWAY_POD" ;;
  "kubectl get pods --namespace kube-system -l k8s-app=kube-dns"*) printf '%s' "\${STUB_DNS_POD-10.244.0.3}" ;;
  "kubectl get configmap kubeadm-config"*) printf 'networking:\\n  podSubnet: %s\\n' "\${STUB_POD_SUBNET-10.244.0.0/16}" ;;
  "kubectl get gateways.gateway"*status*) printf '%s' "$STUB_ADDRESS" ;;
  "kubectl get service evtivity-ocpp-tls"*) printf '%s' "$STUB_TLS_ADDRESS" ;;
  "kubectl get service --namespace evtivity -l gateway.networking"*externalTrafficPolicy*) printf '%s' "$STUB_POLICY" ;;
  "kubectl get service --namespace evtivity -l gateway.networking"*) printf evtivity-istio ;;
  "kubectl port-forward"*) printf 'Forwarding from 127.0.0.1:1080 -> 80\\nForwarding from 127.0.0.1:1443 -> 443\\n'; exec /bin/sleep 3 ;;
  "kubectl get secret evtivity-credentials"*rotation-phase*) printf '%s' "$STUB_PHASE" ;;
  "kubectl get secret"*jsonpath=*)
    installed || exit 0
    entry() { printf '"%s":"%s"' "$1" "$(printf '%s' "$2" | base64 | tr -d '\\\n')"; }
    urls() {
      for user in API OCPP OCPI WORKER CSS; do
        [ -n "$STUB_NO_URL" ] || { entry "REDIS_URL_$user" "$(has scheme)://x:$1-REDIS_URL_$user@evtivity-redis-master:6379"; printf ,; }
      done
      entry "$2" "postgres://evtivity:$1-owner@evtivity-postgresql:5432/evtivity$(has options)"
    }
    kept() { entry "$1" "$1-of-the-first-run-0123456789ab"; }
    case "$3" in
      evtivity-credentials) [ "$(has rotation)" = false ] || { printf '{'; urls rotated MIGRATE_DATABASE_URL; printf '}'; } ;;
      evtivity-postgresql) printf '{'; kept password; printf '}' ;;
      evtivity-redis) printf '{'; kept redis-password; printf '}' ;;
      evtivity-grafana) printf '{'; kept admin-password; printf '}' ;;
      "$(has secret)") printf '{'; urls stored DATABASE_URL; printf ,; kept JWT_SECRET; printf ,; kept SETTINGS_ENCRYPTION_KEY; printf '}' ;;
    esac ;;
  "kubectl get deployment --namespace evtivity"*dataplane-mode*) [ "$(has mesh)" != ambient ] || echo "ambient ambient" ;;
  "kubectl get deployment --namespace evtivity"*/version*)
    if grep -q '^helm upgrade evtivity ' "$STUB_DIR/calls"; then printf 0.2.0; else printf 0.1.56; fi ;;
  "kubectl get deployment -l app=istiod"*PILOT_ENABLE_AMBIENT*) echo "$STUB_AMBIENT_ENV" ;;
  "kubectl get deployment -l app=istiod"*image*) echo "\${STUB_ISTIOD_IMAGE-docker.io/istio/pilot:1.32.2-distroless}" ;;
  "kubectl get deployment -l app=istiod"*) echo "$STUB_ISTIOD" ;;
  "kubectl get deployment evtivity-grafana evtivity-loki"*) echo "$STUB_MONITORING" ;;
  "kubectl get peerauthentication evtivity-api"*) [ "$(has mode)" = none ] || has mode ;;
  "kubectl get cronjob"*) [ "$(has rotation)" = false ] || echo cronjob ;;
  "kubectl get networkpolicy"*) [ "$(has policies)" = false ] || echo networkpolicy ;;
  "kubectl get statefulset evtivity-postgresql"*) [ "$(has memory)" = none ] || has memory ;;
  "kubectl get pods -A -l k8s-app=istio-cni-node"*) echo "$STUB_CNI" ;;
  "kubectl get pods -A -l app=ztunnel"*image*) echo "\${STUB_ZTUNNEL_IMAGE-docker.io/istio/ztunnel:1.32.2-distroless}" ;;
  "kubectl get pods -A -l app=ztunnel"*) echo "$STUB_ZTUNNEL" ;;
  "kubectl get pods --namespace evtivity -l app.kubernetes.io/instance=evtivity-"*)
    database=$(echo "$*" | sed 's/.*name=\\([a-z]*\\),.*/\\1/'); installed || exit 0
    case "$*" in
      *"!=ambient"*) [ "$(has "$database")" = ambient ] || echo "pod/$database" ;;
      *) [ "$(has "$database")" != ambient ] || echo "pod/$database" ;;
    esac ;;
  "kubectl get pods --namespace evtivity"*"!=ambient"*)
    left=$(has oldpods); [ "$left" = 0 ] || { echo pod/old; echo $((left - 1)) > "$STUB_DIR/oldpods"; } ;;
  "kubectl get nodes"*) echo "$STUB_NODE" ;;
  "kubectl get pod evtivity-network-check"*) printf '%s' "$STUB_CHECK" ;;
  "kubectl config current-context") echo "$STUB_CONTEXT" ;;
  "kubectl apply -f -") cat >> "$STUB_DIR/calls" ;;
  "kubectl create secret generic"*)
    for arg in "$@"; do case "$arg" in --from-file=*) f="\${arg#--from-file=}"; cp "\${f#*=}" "$STUB_DIR/$4-\${f%%=*}" ;; esac; done ;;
  "helm repo add"*) env | grep '^HELM_REPOSITORY' >> "$STUB_DIR/calls" ;;
  "helm list"*) echo "$STUB_RELEASES" ;;
  "helm version"*) printf '%s' "\${STUB_HELM:-v3.14.0}" ;;
  "helm status"*) installed || exit 1 ;;
  "helm history"*)
    installed || { echo "Error: release: not found" >&2; exit 1; }
    printf 'REVISION\\tUPDATED\\tSTATUS\\tCHART\\n1\\tWed Dec 23\\t%s\\tevtivity-csms\\n' "$(has history)"
    [ "$(has good)" = none ] || printf '2\\tWed Dec 23\\tfailed\\tevtivity-csms\\n' ;;
  "helm uninstall evtivity "*) echo none > "$STUB_DIR/history" ;;
  "helm get values evtivity-redis"*) printf 'password: %s\\n' "\${STUB_REDIS_VALUES:-stored-REDIS_URL_API}" ;;
  "helm get values evtivity "*)
    if [ "$(has values)" != none ]; then node "$STUB_HELM_VALUES" get "$STUB_DIR" "$*"; exit 0; fi
    case "$*" in *--all*) ;; *) echo '{}'; exit 0 ;; esac
    printf '{"css":{"env":{"mode":"standby"}},"dependencies":{"postgresHost":"%s","postgresPort":5432,"redisHost":"%s","redisPort":6379},"gatewayAPI":{"gateway":{"annotations":{},"create":%s,"listeners":[{"port":1,"protocol":"%s"}]}},"istio":{"enabled":true,"mesh":"%s","peerAuthentication":{"mode":"STRICT"}},"ocpp":{"tls":{"certSecret":"%s",%s"enabled":true,"port":8443}},"redisTls":{"caKey":"ca.crt","caSecret":"evtivity-redis-tls","enabled":%s},"secrets":{"create":true,"databaseUrl":"","existingSecret":"%s","redisUrls":{}}}\\n' \\
      "\${STUB_POSTGRES:-evtivity-postgresql}" "\${STUB_REDIS:-evtivity-redis-master}" "$(has gateway)" "$(has listener)" "$(has stored)" "$(has certificate)" "$(has clientCa)" "$(has tls)" "$(has secret | sed 's/^evtivity-secrets$//')" ;;
  "helm upgrade --install evtivity-postgresql"* | "helm upgrade --install evtivity-redis"*)
    name=\${3#evtivity-}; label=none
    case "$*" in *dataplane-mode=ambient*) label=ambient ;; esac
    echo "$label" > "$STUB_DIR/$name"
    [ "$name" = redis ] || echo 768Mi > "$STUB_DIR/memory" ;;
  "helm upgrade "*)
    if [ -n "$STUB_HANG" ] && [ "$3" = evtivity ]; then : > "$STUB_DIR/hanging"; exec /bin/sleep 30; fi
    [ "$3" != evtivity ] || { echo none > "$STUB_DIR/stored"; echo false > "$STUB_DIR/rotation"; }
    mode=STRICT
    for arg in "$@"; do case "$arg" in
      istio.mesh=*) echo "\${arg#*=}" > "$STUB_DIR/stored" ;;
      istio.peerAuthentication.mode=*) mode=\${arg#*=} ;;
      networkPolicy.enabled=*) echo "\${arg#*=}" > "$STUB_DIR/policies" ;;
      credentialRotation.enabled=*) echo "\${arg#*=}" > "$STUB_DIR/rotation" ;;
      redisTls.enabled=*) echo "\${arg#*=}" > "$STUB_DIR/tls" ;;
    esac; done
    has stored > "$STUB_DIR/new"; mv "$STUB_DIR/new" "$STUB_DIR/mesh"
    if [ "$(has mesh)" = ambient ]; then echo "$mode" > "$STUB_DIR/mode"; else echo none > "$STUB_DIR/mode"; fi
    if [ "$2" = evtivity ] || [ "$3" = evtivity ]; then
      for arg in "$@"; do case "$arg" in */domain.yaml) cp "$arg" "$STUB_DIR/domain.yaml" ;; esac; done
      late=no
      case "$*" in *"$STUB_FAIL_LATE"*) late=yes ;; esac
      [ "$(has values)" = none ] || node "$STUB_HELM_VALUES" upgrade "$STUB_DIR" "$*" "$late"
    fi
    case "$*" in *"$STUB_FAIL_LATE"*) echo "the cluster said no" >&2; exit 1 ;; esac
    echo deployed > "$STUB_DIR/history" ;;
esac
`;

// curl answers as a gateway that does what the installed values say.
const CURL = `#!/bin/sh
echo "curl $*" >> "$STUB_DIR/calls"
host=$(echo "$*" | sed -n 's/.*-H Host: \\([^ ]*\\) .*/\\1/p')
case "$*" in
  *auth/refresh*)
    [ -z "$STUB_NO_API" ] || { printf 'HTTP/1.1 503 x\\r\\n'; exit 0; }
    printf 'HTTP/1.1 401 Unauthorized\\r\\nset-cookie: csms_refresh=; Path=/; HttpOnly%s\\r\\n' "\${STUB_SECURE-; Secure}" ;;
  *)
    [ -z "$STUB_HTTP" ] || { printf '%s' "$STUB_HTTP"; exit 0; }
    if grep -q "ocppHttpHosts:.*\\"$host\\"" "$STUB_DIR/domain.yaml" 2>/dev/null || grep -q "ocppHttpHosts\\":\\[[^]]*\\"$host\\"" "$STUB_DIR/values"; then printf '426 '; else printf '301 https://%s/' "$host"; fi ;;
esac
`;

/** A directory with the stub commands and the state of the cluster. */
export function prepare(env, cluster, failOn) {
  const dir = mkdtempSync(join(tmpdir(), 'install-'));
  dirs.push(dir);
  writeFileSync(join(dir, 'calls'), '');
  for (const [name, value] of Object.entries(cluster)) writeFileSync(join(dir, name), `${value}\n`);
  // The real openssl, with its calls written down. Waiting costs next to no time.
  // s_client gets the certificate of the Secret, as from a gateway that presents it.
  const openssl = `#!/bin/sh\necho "openssl $*" >> "${dir}/calls"\nif [ "$1" = s_client ]; then case "$*" in *"-servername ocpp"*) [ -z "$STUB_PRESENTED_OCPP" ] || STUB_PRESENTED=$STUB_PRESENTED_OCPP ;; esac; printf '%s' "\${STUB_PRESENTED:-$STUB_TLS_CRT}" | base64 --decode; exit 0; fi\nPATH="\${PATH#*:}" exec openssl "$@"\n`;
  for (const [name, text] of [['helm', STUB], ['kubectl', STUB], ['openssl', openssl], ['curl', CURL], ['sleep', '#!/bin/sh\nexec /bin/sleep 0.02\n']]) {
    writeFileSync(join(dir, name), text);
    chmodSync(join(dir, name), 0o755);
  }
  // Commands whose arguments a test wants to see.
  for (const name of (env.STUB_WATCH ?? '').split(' ').filter(Boolean)) {
    writeFileSync(join(dir, name), `#!/bin/sh\nprintf '%s\\n' "${name} $*" >> "${dir}/calls"\nPATH="\${PATH#*:}" exec ${name} "$@"\n`);
    chmodSync(join(dir, name), 0o755);
  }
  return {
    dir,
    env: { PATH: `${dir}:${process.env.PATH}`, HOME: dir, STUB_DIR: dir, STUB_FAIL: failOn, STUB_FAIL_LATE: 'nothing', STUB_CONTEXT: 'other', STUB_TLS_SECRET: 'none', STUB_HELM_VALUES: helmValues, ...ANSWERED, ...env },
  };
}
/** Block YAML of nested maps as "a.b=value ", quotes removed. Lists are left out. */
function flat(text) {
  const path = [];
  let out = '';
  for (const line of text.split('\n')) {
    const [, indent, key, value] = /^( *)([\w-]+):(?: (.*))?$/.exec(line) ?? [];
    if (key == null) continue;
    path.length = indent.length / 2;
    path.push(key);
    if (value != null) out += `${path.join('.')}=${value.replace(/^'(.*)'$/, '$1').replaceAll("''", "'")} `;
  }
  return out;
}
const inputOf = (answers) => answers.map((answer) => `${answer}\n`).join('');
function result(run, dir, cluster) {
  const calls = readFileSync(join(dir, 'calls'), 'utf8');
  // Each "helm upgrade" with the values of its first file with passwords in place of "-f <file>", as "path=value ".
  const upgrades = calls.split('\n').filter((l) => l.startsWith('helm upgrade ')).map((line, i) => {
    const file = join(dir, `secrets-${i + 1}`);
    return existsSync(file) ? line.replace(/-f \S+-secrets\.yaml /, () => flat(readFileSync(file, 'utf8'))) : line;
  });
  const releases = upgrades.filter((l) => l.includes('--set fullnameOverride'));
  const after = Object.fromEntries(Object.keys(cluster).map((name) => [name, readFileSync(join(dir, name), 'utf8').trim()]));
  return { ...run, files: dir, calls, upgrades, releases, releaseCalls: calls.split('\n').filter((l) => l.includes('--set fullnameOverride')), release: releases[0], cluster: after };
}

/** Runs the script on a cluster (or on the one an earlier run left, its "cluster"). */
export function install(answers, env = {}, cluster = FRESH, failOn = 'nothing') {
  const at = prepare(env, cluster, failOn);
  const run = spawnSync('bash', [script], { input: inputOf(answers), encoding: 'utf8', env: at.env });
  return result(run, at.dir, cluster);
}
/** The same without waiting, for many runs at once. */
export async function installAsync(answers, env = {}, cluster = FRESH) {
  const at = prepare(env, cluster, 'nothing');
  const child = spawn('bash', [script], { env: at.env });
  let stdout = '';
  child.stdout.on('data', (data) => (stdout += data));
  child.stderr.resume();
  child.stdin.on('error', () => {});
  child.stdin.end(inputOf(answers));
  const status = await new Promise((resolve) => child.on('close', resolve));
  return result({ status, stdout }, at.dir, cluster);
}

export const KEEP = { ...ASKED, DOMAIN: undefined, KEEP_SETTINGS: 'true' };
