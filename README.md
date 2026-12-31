<p align="center">
  <img src="assets/evtivity-logo.svg" alt="EVtivity" width="80" height="80" />
</p>

<h1 align="center">EVtivity CSMS Helm Chart</h1>

<p align="center">
  <a href="https://github.com/EVtivity/evtivity-csms-helm/releases/latest"><img src="https://img.shields.io/github/v/release/EVtivity/evtivity-csms-helm?label=Release&color=4ade80" alt="Release" /></a>
  <a href="https://github.com/EVtivity/evtivity-csms/blob/main/LICENSE.md"><img src="https://img.shields.io/badge/License-BUSL--1.1-blue.svg" alt="License: BUSL-1.1" /></a>
  <img src="https://img.shields.io/badge/Helm-3.12%2B-0F1689.svg" alt="Helm" />
  <img src="https://img.shields.io/badge/Kubernetes-1.26%2B-326CE5.svg" alt="Kubernetes" />
</p>

Helm chart for deploying [EVtivity CSMS](https://github.com/EVtivity/evtivity-csms) on Kubernetes.

## Prerequisites

- Kubernetes 1.26+, or 1.34+ with the Envoy Gateway that the install script installs (on an older cluster it stops and names a value for `ENVOY_GATEWAY_VERSION` that fits)
- Helm 3.12+
- For the install script: OpenSSL, and curl to check HTTPS

## Quick Start (minikube)

```bash
minikube start --cpus=4 --memory=8192
./scripts/install.sh
```

8 GB is enough for all services, monitoring and simulators included. Give Docker Desktop at least 10 GB (Settings > Resources).

The script installs all dependencies (Istio or Envoy Gateway, PostgreSQL, Redis), generates TLS certificates, and deploys the CSMS.

After install, start the tunnel in a separate terminal (keeps running):

```bash
minikube tunnel
```

Then add hostnames to `/etc/hosts` using the tunnel IP (usually `127.0.0.1`):

```bash
echo "127.0.0.1 csms.evtivity.local portal.evtivity.local api.evtivity.local ocpp.evtivity.local" | sudo tee -a /etc/hosts
```

Check pod status:

```bash
kubectl get pods -n evtivity
```

The install script prints the admin email and password on completion. Save the password - you must change it on first login.

Access the dashboard at `http://csms.evtivity.local`.

## Install

From a checkout of this repository:

```bash
./scripts/install.sh
```

Or from the chart package, without Git. Replace the version with the release you want:

```bash
helm pull oci://ghcr.io/evtivity/charts/evtivity-csms --version 0.1.56 --untar
bash evtivity-csms/scripts/install.sh
```

The script prompts for gateway implementation (Istio or Envoy Gateway), installs PostgreSQL, Redis, generates OCPP TLS certificates, and deploys the CSMS chart with random secrets.

It asks for the domain of the web addresses. Press Enter for `evtivity.local`, a test install over HTTP. For your own domain with HTTPS see [Your Own Domain](#your-own-domain).

It also asks whether to encrypt (Istio) or restrict (Envoy Gateway) the traffic between the services. Both are off by default: see [Traffic Between the Services](#traffic-between-the-services). On a working install it upgrades: see [Upgrading](#upgrading).

To provide your own secrets:

```bash
JWT_SECRET="$(openssl rand -hex 32)" SETTINGS_ENCRYPTION_KEY="$(openssl rand -hex 32)" \
  POSTGRES_PASSWORD="<password>" REDIS_PASSWORD="<password>" ./scripts/install.sh
```

`JWT_SECRET` and `SETTINGS_ENCRYPTION_KEY` need at least 32 characters. A second run of the script keeps the keys and the PostgreSQL password of the first one. Use letters and digits only in the passwords: they become part of a connection URL.

The bundled PostgreSQL and Redis use pinned Bitnami chart versions that were tested with this chart (PostgreSQL 18.12.4, Redis 25.5.3). `POSTGRES_CHART_VERSION` and `REDIS_CHART_VERSION` override them. Redis chart 27 and later do not start with the per-service ACL users: they mount the ACL file into a read-only configuration volume.

The script installs the CSMS chart with `helm upgrade --install --wait` (timeout `CSMS_WAIT_TIMEOUT`, default `15m`). Helm then also waits for the OCPP TLS LoadBalancer to get an address. On a cluster without a load balancer provider (kind, or minikube without `minikube tunnel` or the metallb addon), set `CSMS_WAIT=false`.

To use external databases instead of bundled ones, answer `n` to the PostgreSQL or Redis question. The script then asks for the connection details. A server whose host is set in the environment counts as external, and the script asks only for its missing passwords:

```bash
POSTGRES_HOST=db.example.com POSTGRES_PASSWORD="<password>" REDIS_HOST=redis.example.com ./scripts/install.sh
```

## Uninstall

```bash
./scripts/uninstall.sh
```

Removes all Helm releases and the Secrets of the install script, then asks whether to delete the PVCs. The namespace stays; delete it with `kubectl delete namespace evtivity`. Istio or Envoy Gateway stays too, because other applications may use it. The script prints how to remove Istio.

## Upgrading

Read the [release notes](https://github.com/EVtivity/evtivity-csms/releases) first. Then upgrade with the chart package of the version you want. This needs Helm 3.14 or later and no checkout of this repository:

```bash
helm upgrade evtivity oci://ghcr.io/evtivity/charts/evtivity-csms --version 0.1.56 \
  --namespace evtivity --reset-then-reuse-values
```

`--reset-then-reuse-values` keeps the values you set yourself and takes the defaults of the new chart for all others. `--reuse-values` would leave out settings that are new in the chart.

Or run `scripts/install.sh` of the new version, from its package or a checkout. On a working install it asks "Upgrade and keep all settings?" first:

- Yes, the default, runs the command above. With `DOMAIN` or another variable of [Your Own Domain](#your-own-domain) it also changes the web addresses. When the gateway serves HTTPS, the script checks it at the end. The script stops when a variable such as `REDIS_TLS` or `OCPP_TLS_HOSTS` asks for something the release does not have, because this path does not apply it. When an earlier run stopped while it turned the encryption on or off, this upgrade ends with the encryption on.
- No goes through every question again and resets the values that you set outside the script. It keeps the passwords and keys in use, also with credential rotation, TLS to Redis and to an external PostgreSQL, and an OCPP certificate of your own. To go back to Redis without TLS set `REDIS_TLS=false`. It also keeps the domain, the certificate and HTTPS. The script stops when the release uses a Gateway of your own, when it has routes or listeners of your own that the run would lose, and when it cannot read the state of the release. A database restarts when its settings change; the script says so first.

`KEEP_SETTINGS=true` or `false` answers the question. To change a setting of the script on a working install, set its variable together with `KEEP_SETTINGS=false`. To turn on an option that is new in the chart and keep all settings, add its value to the command above, for example the [encryption](#turn-it-on-or-off) or the [network policies](#network-policies-with-envoy-gateway).

From a checkout, use `git checkout main && git pull` (or the tag of a version) and `.` in place of the package address and its version. Each release has one chart version with the same number, and the chart uses the images of its own version. Do not set only `image.tag` to another version.

With Argo CD or Flux, point the application at the same package address, or at this repository and a release tag.

Database migrations run in a `pre-install`/`pre-upgrade` hook job. Helm runs it before it creates or updates the Deployments, so pods never start against an old or empty schema, `helm install --wait` and `helm upgrade --wait` work, and a failed migration stops the release with the old pods still running. PostgreSQL must be reachable before the chart installs (the bundled PostgreSQL is its own release, installed first). Because the chart's Secret does not exist yet when the hook runs, the job reads `DATABASE_URL` from a short-lived hook Secret rendered from `secrets.databaseUrl` (deleted when the hooks succeed), from `secrets.existingSecret`, or with credential rotation from `<fullname>-credentials`. The settings seed job (`post-install`/`post-upgrade`) runs after the migration and the new app settings.

Helm waits for the migration hook up to `--timeout` (default `5m`). A migration that builds an index over a large table (`CREATE INDEX CONCURRENTLY`, which keeps the services writing during the build) takes longer: about 20 to 40 minutes per 100 million meter value rows. Pass a longer timeout, such as `--timeout 60m`, to `helm upgrade` on a large database. A hook that times out fails the release while the job keeps running, and the next `helm upgrade` waits for the migration lock before it continues.

**Upgrading to per-service Redis users (0.1.38).** `secrets.redisUrl` and the Secret key `REDIS_URL` were replaced by one URL per service (see [Redis Access Control](#redis-access-control)). The chart refuses to render while `secrets.redisUrl` is set or a URL of an enabled service is missing.

1. Create the five users in Redis. Keep the credential the running pods use. With the bundled Redis, re-running `scripts/install.sh` does this step and the next one.
2. Upgrade with `--set secrets.redisUrl=` and the five `secrets.redisUrls.*` values, or add the five `REDIS_URL_*` keys to your existing Secret. Pods switch users as they roll. A pod that starts without its key fails with `CreateContainerConfigError` while the old pods keep running.
3. When every pod runs the new version, disable or rotate the old credential.

**Upgrading an install with Istio from 0.1.56 or earlier.** These releases rendered a `PeerAuthentication` and `AuthorizationPolicies` with `istio.enabled: true`. They work only on pods that are part of a mesh, which neither the chart nor the script did.

- If you put the pods into a mesh yourself, the upgrade keeps these rules unchanged. The chart sees it by a label of the namespace (`istio-injection=enabled`, `istio.io/rev` or `istio.io/dataplane-mode=ambient`) or by the annotation `sidecar.istio.io/inject: "true"` in the pod annotations of your values.
- `helm template` and Argo CD cannot read the namespace. With them set `istio.keepEarlierRules: true` before you upgrade, or the rules go.
- The chart supports `istio.mesh: ambient` as the way forward. To switch from sidecars, remove the label from the namespace, then turn the [encryption](#turn-it-on-or-off) on.
- If your pods are in no mesh, the rules had no effect, and the upgrade removes them.

**What an upgrade from 0.1.56 or earlier changes about the web addresses.** With unchanged values the host names, the listeners and `CORS_ORIGIN` stay as they are.

- With the default `gatewayAPI.routes` the API also answers under `/v1` on the hosts of the dashboard and the portal, and the pages call it there. The API host stays. Routes that you wrote yourself are not changed.
- `OCPI_BASE_URL` follows the host of the `ocpi` route when `ocpi.env.baseUrl` is empty. Before, partners got `http://localhost:7104`. The two OCPI simulators call the OCPI server inside the cluster.
- The pods of the dashboard and the portal restart by themselves when a host name changes. This upgrade restarts them once.
- Without a rule of a service that is off, a route now keeps its other rules. Before, the whole route was left out.
- An installed Envoy Gateway keeps its version. New installs get 1.10.1. Version 1.3, which earlier scripts installed, gets no more fixes.

**More memory for the bundled PostgreSQL.** Up to 0.1.56 the script gave it the default of the Bitnami chart: 192 MB of memory, where Kubernetes can kill it under load, for example during a conformance run. The script now sets a limit of 768 MB and requests 256 MB and 0.1 CPU. A run that keeps all settings does not touch PostgreSQL. To give it the memory there, run this once. PostgreSQL restarts, and the service shows errors for about a minute:

```bash
helm upgrade evtivity-postgresql postgresql --repo https://charts.bitnami.com/bitnami --version 18.12.4 \
  -n evtivity --reset-then-reuse-values --wait \
  --set primary.resources.requests.cpu=100m --set primary.resources.requests.memory=256Mi \
  --set primary.resources.limits.cpu=750m --set primary.resources.limits.memory=768Mi
```

To reload the same version (pulls fresh images):

```bash
helm upgrade evtivity . --namespace evtivity --reset-then-reuse-values --set image.pullPolicy=Always
```

To restart all pods without changing Helm values:

```bash
kubectl rollout restart deployment -n evtivity
```

## Services

| Service | Default Port | Description |
|---------|-------------|-------------|
| API | 3001 | REST API (Fastify) |
| OCPP | 7103 (ws), 8443 (wss) | OCPP 1.6/2.0.1/2.1 WebSocket server |
| OCPI | 3002 | OCPI 2.2.1/2.3.0 roaming server |
| CSMS | 80 | Operator dashboard (React + Nginx) |
| Portal | 80 | Driver portal (React + Nginx) |
| Worker | - | Background job processor (BullMQ) |
| CSS | - | Charging station simulator (internal, off by default: `css.enabled`) |

Each service can be toggled with `{service}.enabled` and configured with `replicaCount`, `resources`, `nodeSelector`, `tolerations`, and `affinity`. API, OCPP, and the worker support HPA autoscaling (`{service}.autoscaling.enabled`, `minReplicas`, `maxReplicas`, `targetCPUUtilization`). The worker scales on CPU from 1 to 4 replicas when enabled. Keep it at one replica when `worker.env.octtOcspResponderUrl` is set: the chart refuses more.

## Charging Station Connections

Stations reach the OCPP server through up to three entry points. `<ocpp host>` is `ocpp.<gatewayAPI.domain>` (default `ocpp.evtivity.local`), unless `gatewayAPI.hosts.ocpp` names another. `<tls address>` is the DNS name or IP address of the `<release>-ocpp-tls` LoadBalancer Service (`kubectl get svc <release>-ocpp-tls -n <namespace>`).

| Security profile | Station URL | Values | Default | The station needs |
|------------------|-------------|--------|---------|-------------------|
| 0 and 1 | `ws://<ocpp host>/<stationId>` | Without a certificate always. With `gatewayAPI.tls.secretName`: only the hosts in `gatewayAPI.ocppHttpHosts` | On over HTTP. With HTTPS off in the chart, on with `scripts/install.sh` | Profile 1: its Basic Auth password. No TLS. |
| 2 | `wss://<ocpp host>/<stationId>` | `gatewayAPI.tls.secretName`, and `ocpp.env.trustedProxyCidrs` set to the gateway pod range | Off | Its Basic Auth password and the CA of the gateway certificate |
| 3 (mutual TLS) | `wss://<tls address>:8443/<stationId>` | `ocpp.tls.enabled`, `ocpp.tls.certSecret`, `ocpp.tls.port` | Off (`scripts/install.sh` turns it on and creates the Secret) | A client certificate: from the CSMS (Settings > Security > Charger Certificates), or signed by the Secret's `ca.crt`. And the CA that signed its `tls.crt` |

Profiles 0 and 1 use no TLS, so the password of the station travels readable. Use `wss://` where a station can. When no station needs `ws://` any more, turn it off: `KEEP_SETTINGS=true OCPP_HTTP_HOSTS=none ./scripts/install.sh`, or empty `gatewayAPI.ocppHttpHosts`.

Profile 2 terminates TLS at the gateway. The gateway forwards `X-Forwarded-Proto`, and the OCPP server trusts it only from the CIDRs in `ocpp.env.trustedProxyCidrs`. Without them it refuses profile 2 stations. See [Your Own Domain](#your-own-domain).

Stations reject a wildcard certificate unless `AllowCSMSTLSWildcards` (2.1) or `AllowCentralSystemTLSWildcards` (1.6) is true, and both default to false. Give the OCPP host its own certificate that names it exactly (`gatewayAPI.tls.ocppSecretName`, or `OCPP_CERT_SECRET` for the script). A profile 2 station can also connect to `wss://<tls address>:8443/<stationId>` without a client certificate.

`ocpp.tls.enabled` is false by default. With it on, `ocpp.tls.certSecret` is required: the chart refuses to render without it. Profile 3 runs on its own LoadBalancer Service on `ocpp.tls.port` (8443) with TCP passthrough: the OCPP server terminates TLS and checks the client certificate. The Secret named in `ocpp.tls.certSecret` holds `tls.crt` (the server certificate, which names `<tls address>` exactly, with no wildcard), `tls.key` and `ca.crt` (the CA of the client certificates you sign yourself). Without `ca.crt` the pod does not start, unless `ocpp.tls.clientCa` is false: set that only when the CSMS signs the client certificates of all stations. Set `api.env.stationTlsUrl` to `wss://<tls address>:8443` so the CSMS can move connected OCPP 2.1 stations to TLS. The certificates of the CSMS need this address too: a gateway that ends the encryption never passes a client certificate on. Use `ocpp.tls.serviceAnnotations` for cloud load balancer settings, such as an AWS NLB. See [OCPP TLS](#ocpp-tls).

```yaml
ocpp:
  tls:
    enabled: true
    port: 8443
    certSecret: my-ocpp-tls-secret
api:
  env:
    stationTlsUrl: "wss://ocpp-tls.example.com:8443"
```

## Configuration

All configuration is in `values.yaml`. Override with `--set` flags or a custom values file.

### Secrets

| Parameter | Description |
|-----------|-------------|
| `secrets.databaseUrl` | PostgreSQL connection string |
| `secrets.redisUrls.api` | Redis URL of the `api` ACL user |
| `secrets.redisUrls.ocpp` | Redis URL of the `ocpp` ACL user |
| `secrets.redisUrls.ocpi` | Redis URL of the `ocpi` ACL user (required when `ocpi.enabled`) |
| `secrets.redisUrls.worker` | Redis URL of the `worker` ACL user |
| `secrets.redisUrls.css` | Redis URL of the `css` ACL user (required when `css.enabled`) |
| `secrets.jwtSecret` | JWT signing secret |
| `secrets.settingsEncryptionKey` | AES-256 encryption key for settings |

For GitOps or Vault workflows, set `secrets.create: false` and `secrets.existingSecret: my-secret-name`. The Secret must contain: `DATABASE_URL`, `REDIS_URL_API`, `REDIS_URL_OCPP`, `REDIS_URL_OCPI`, `REDIS_URL_WORKER`, `REDIS_URL_CSS`, `JWT_SECRET`, `SETTINGS_ENCRYPTION_KEY`.

Each pod reads only the keys it uses, one `secretKeyRef` each, never the whole Secret: every service gets `DATABASE_URL` and its own `REDIS_URL_<SERVICE>` as `REDIS_URL`; the API also gets `JWT_SECRET` and `SETTINGS_ENCRYPTION_KEY`; OCPP, the worker and OCPI get `SETTINGS_ENCRYPTION_KEY`; the simulator gets neither. Other keys in an existing Secret are no longer loaded into the pods.

With [Credential Rotation](#credential-rotation) on, the database and Redis URLs move to the job-owned Secret `<fullname>-credentials` once, and the services read them from there.

### Redis Access Control

Each service connects to Redis as its own ACL user. `redis/acl-rules.conf` lists the users and what each may do:

| User | Keys | Channels |
|------|------|----------|
| `api` | response cache (`rc:*`), shared API rate limit counters (`rl:*`), attestation nonces, SIM provider locks and limits (`sim:*`), the payment process watch key (read only) | core channels, `depot_system_changed` (bus depot interface), simulator channels |
| `ocpp` | station connection registry (`ocpp:conn:*`), known-good station credential digests (`ocpp:auth:*`) | core channels |
| `worker` | BullMQ queues (`bull:*`), maintenance (`mfl:*`), station message (`sml:*`) and job (`wkl:*`) locks, the payment process watch key, the station connection registry (read only) | core channels |
| `ocpi` | OCPI pull locks (`opl:*`) | `ocpp_commands`, `ocpp_command_results`, `csms_events`, `ocpi_*` |
| `css` | none | `css_commands`, `css_command_results` |

Every user may run all commands except the `@dangerous` category (`CONFIG`, `MODULE`, `FLUSHALL`, `KEYS`, `REPLICAOF`, `SHUTDOWN`, `ACL SETUSER` and others), plus `INFO`, which BullMQ needs. A leaked simulator or OCPI credential can no longer command stations, read queued jobs, or reconfigure Redis. No service uses the Redis `default` user.

**Bundled Redis.** `scripts/install.sh` creates the five users in the Bitnami Redis release (`auth.acl.users`), with generated passwords unless `REDIS_API_PASSWORD`, `REDIS_OCPP_PASSWORD`, `REDIS_OCPI_PASSWORD`, `REDIS_WORKER_PASSWORD` or `REDIS_CSS_PASSWORD` is set, and passes each service its URL. `REDIS_PASSWORD` stays the password of the Redis `default` (admin) user.

**External Redis.** Create the users before you install or upgrade the chart. Redis 7 or later is required for the `%R~` read-only key rule. This prints one `ACL SETUSER` command per user. Replace each `CHANGE_ME_*` with a password (URL-safe, no commas):

```bash
awk '$1 == "user" { name = $2; $1 = $2 = ""; printf "ACL SETUSER %s reset on >CHANGE_ME_%s%s\n", name, toupper(name), $0 }' redis/acl-rules.conf
```

Run the commands with `redis-cli` as an admin user, then persist them (`ACL SAVE` with an ACL file, or `CONFIG REWRITE`). Set `secrets.redisUrls.<user>` to `redis://<user>:<password>@<host>:<port>` (or `rediss://` for TLS). To install against a Redis without ACL support, set all five URLs to the same URL.

**Rules on upgrade.** A release can add a key prefix or channel to a user. A `pre-install`/`pre-upgrade` hook job (`redisAcl.sync.enabled`, default `true`) applies `redis/acl-rules.conf` to the five users before the migration and before any Deployment changes: `ACL SETUSER <user> resetkeys resetchannels nocommands clearselectors <rules>`, so passwords stay as they are. It connects to `dependencies.redisHost` as `redisAcl.admin.user` (default `default`) with the password from `redisAcl.admin.passwordSecret` (default: the bundled Redis Secret `<release>-redis`, key `redis-password`). It persists the rules in the object the Redis loads its ACL file from at start (`redisAcl.aclFile`; default: the bundled Bitnami Secret `<release>-redis-acl`, or the ConfigMap `<release>-redis-configuration` of older Bitnami charts), else with `ACL SAVE` or `CONFIG REWRITE`. A failure stops the upgrade with the old pods running. Without the admin password Secret the job changes nothing.

With an external Redis, apply the rules of the new release before you upgrade, then persist them as above. This prints one command per user and keeps the passwords:

```bash
awk '$1 == "user" { name = $2; $1 = $2 = ""; printf "ACL SETUSER %s resetkeys resetchannels nocommands clearselectors%s\n", name, $0 }' redis/acl-rules.conf
```

Or set `redisAcl.admin` (and `redisAcl.aclFile` when the Redis loads its ACL file from a Secret or ConfigMap) so the hook does it. Managed caches that manage users through their own API (ElastiCache, Memorystore, Azure Cache) need the change there; set `redisAcl.sync.enabled: false`. The worker checks its lock key grants at start and exits with an error naming the missing grant, so a missed step fails the rollout instead of the background jobs.

### Redis TLS

Off by default. With TLS on, the per-service passwords and all Redis traffic are encrypted between the pods and Redis. The bundled Redis does not need it with `istio.mesh: ambient`, which encrypts the same traffic.

**Bundled Redis.** Run `REDIS_TLS=true ./scripts/install.sh` (or answer yes to the TLS prompt), on a working install `KEEP_SETTINGS=false REDIS_TLS=true ./scripts/install.sh` (see [Upgrading](#upgrading)). The script stores the Redis server certificate in the Secret `<release>-redis-tls` (`tls.crt`, `tls.key`, `ca.crt`), starts Bitnami Redis with TLS only on port 6379 (`tls.enabled`, no client certificates), switches the service URLs to `rediss://`, and sets `redisTls.enabled` and `redisTls.caSecret`. The certificate covers `<release>-redis-master` (short, namespace, and cluster names), the headless pod names, and `localhost`.

- Self-signed (default): the script makes a private CA and the server certificate (P-256, 10 years).
- cert-manager: set `REDIS_TLS_ISSUER` (and `REDIS_TLS_ISSUER_KIND`, default `ClusterIssuer`). The script creates a `Certificate` and waits for it. Use a CA or self-signed issuer, so the Secret carries `ca.crt`.

An existing `<release>-redis-tls` Secret is kept on a re-run, so the running Redis and the services keep the same CA.

**Chart values.** `redisTls.enabled: true` with `redisTls.caSecret` (and `redisTls.caKey`, default `ca.crt`) gives every service `REDIS_TLS_CA_PEM` from that Secret, and the services verify the Redis certificate against it. The chart refuses to render while a URL of an enabled service is not `rediss://`. A Redis with a certificate from a public CA (a managed Redis) needs only `rediss://` URLs, not `redisTls`.

**External Redis with a private CA.** Run the install script with `REDIS_TLS=true REDIS_TLS_CA_SECRET=<secret with ca.crt>`, or set the values above yourself.

### Settings in Deployment Values

The settings job (`templates/seed-settings-job.yaml`, every install and upgrade) runs `scripts/apply-config-settings.mjs` from the migrate image. It writes only deployment settings into the database:

| Group | Values | Database keys |
|---|---|---|
| Secrets | `appSettings.sensitive.*` (or `appSettings.sensitive.existingSecret`) | every key ending in `Enc`, stored encrypted |
| Object storage | `appSettings.s3.*` | `s3.*` (see [Object Storage Settings](#object-storage-settings)) |
| Mobile app | `appSettings.mobile.*` | `mobile.*` |
| Network limits | `appSettings.notifications.webhookAllowedPrivateHosts`, `appSettings.guest.startsPerIpPerHour`, `declinesPerIpPerHour` | the same keys |
| Update check | `appSettings.system.updateCheckEnabled` | `system.updateCheckEnabled` |

An empty value is skipped, so the stored value stays. A rerun with the same values changes no row. The job records each run (when, the keys it wrote, the keys it ignored, names only) in the CSMS System Information dialog under Deployment Values.

Every other setting is set in the CSMS Settings, and the database is its only home: the company details, the security policy (required MFA, passwords, sessions), OCPP timing and data plans, payments, AI, notifications, sustainability, smart charging and every feature switch. Each has a default from the migrations, and a dashboard edit survives every upgrade. The comment above `appSettings` in `values.yaml` names each group and where to set it.

A value for a dashboard setting in a values file (an older values file, or `helm upgrade --reuse-values` from an earlier release) is ignored. The install notes list each one with where to set it in the CSMS, and the settings job log names it (`Ignored N settings set in deployment values: ...`, never a value) and records it under Deployment Values in System Information. The chart passes the job the names of these settings, without the `appSettings.` prefix, in `ignored-settings.json` of the app settings ConfigMap. From v0.2.0 the chart refuses them. Nothing is lost on the upgrade: the values earlier releases wrote stay in the database, and the job no longer resets them. The publishable and identifier values of `appSettings.sensitive` (the Stripe publishable key, the reCAPTCHA site key, the Twilio account SID and number, the Hubject URLs and client id, the Google tags) are dashboard settings too.

Names removed in earlier releases still fail the render: the data retention values, `appSettings.stripe.currency` and `appSettings.pricing.currency`, `appSettings.stripe.preAuthAmountCents` and `platformFeePercent`, the AI sampling values (`temperature`, `topP`, `topK`), `appSettings.sensitive.chatbotAiApiKey` and `supportAiApiKey`, and the SIM and payment terminal secrets as plain values.

### Payment Secrets

| Parameter | Setting |
|-----------|---------|
| `appSettings.sensitive.stripeSecretKey` | Stripe secret or restricted key |
| `appSettings.sensitive.stripeWebhookSecret` | Signing secret of the Stripe platform webhook endpoint |
| `appSettings.sensitive.stripeConnectWebhookSecret` | Signing secret of the Stripe Connect webhook endpoint |
| `appSettings.sensitive.adyenApiKey` | Adyen API key |
| `appSettings.sensitive.adyenHmacKey` | Adyen webhook HMAC key (hex) |
| `appSettings.sensitive.adyenHmacKeyPrevious` | Previous Adyen HMAC key, accepted during a rotation |
| `appSettings.sensitive.adyenWebhookPassword` | Adyen webhook Basic auth password |

The payment provider, amounts and the Adyen account are set in Settings > Payment.

### Load Management Settings

| Parameter | Setting |
|-----------|---------|
| `loadManagement.allowSimulatedEnergyAssets` | Allows simulated battery and solar readings in load management in the API and worker, and in the demo seed job (`seedDemo`), `ENERGY_ASSETS_ALLOW_SIMULATED`: `false` (default) or `true`. Simulated readings are not real site data, so keep it `false` in production |

### Database Connections

Each api, ocpp, ocpi, worker and css pod pools `dependencies.postgresPoolMax` connections (default 10, env `DB_POOL_MAX`). Keep the sum over all pods, with HPA at `maxReplicas` plus one migrate or seed job, below the PostgreSQL `max_connections` minus its reserved connections (stock PostgreSQL: 100 minus 3).

| Setup | Pods | Connections |
|-------|------|-------------|
| Defaults (api, ocpp, worker at 1 replica) | 3 | 30 |
| HPA at 5 api and 5 ocpp, worker, ocpi | 12 | 120 |
| HPA at 5 api, 5 ocpp, 4 worker, ocpi | 15 | 150 |

Raise `max_connections` on the database or lower the pool for the second case. The OCPP server authenticates at most half its pool of station connections at once and queues the rest, so a reconnect wave leaves connections for connected stations.

### Database Storage

The chart does not run PostgreSQL. `scripts/install.sh` installs the Bitnami PostgreSQL chart with its default volume size (8 Gi), which a large network outgrows. It allows PostgreSQL 768 MB of memory (Bitnami preset `small`). Raise `primary.resources` for a large network. Size the database disk for your station count: set `primary.persistence.size` on that release, or size your own database.

Every OCPP message is a row in `ocpp_message_logs`, heartbeats included, and every meter reading is a row in `meter_values`. On a test network of about 2,000 simulated stations that stayed connected, the database reached 90 GB: 57 GB in `ocpp_message_logs` (about 100 million rows at 30 days) and 32 GB in `meter_values` (about 61 million rows). The simulator in chaos mode (`css.env.mode: chaos`) and the demo data (`seedDemo`, 2,000 simulated stations) produce this kind of volume.

Set how many days each table keeps in the CSMS under **Settings > Data Retention**: OCPP messages, meter values, logs, audit history, sign-in tokens, AI data and SIM data. The chart sets no retention. It ignores an old retention value equal to the older chart default and refuses any other (`appSettings.logs.*RetentionDays`, `appSettings.audit.retentionDays`, `appSettings.refreshTokens.retentionDays`, `appSettings.sim.sessionsRetentionDays`, `appSettings.ai.conversationRetentionDays`, `appSettings.aiInsights.retentionDays`). See [Data Retention](https://evtivity.com/docs/configuration/data-retention) for every retention setting and the prune jobs.

### Credential Rotation

Off by default. With `credentialRotation.enabled: true`, a CronJob rotates the PostgreSQL and Redis passwords of the services on `credentialRotation.schedule` (default 03:00 on the 1st of each month), without downtime. It needs admin credentials for both servers, so you turn it on deliberately.

**How a run works.**

1. Preflight. The job checks every connection and server setting first and changes nothing when one fails.
2. New credentials next to the old ones:
   - PostgreSQL: the services log in as one of two alternating roles, `<appUser>` and `<appUser>_clone` (default `evtivity_app`), both members of `groupRole` (`evtivity_app_group`), which holds the table, sequence and function privileges. The idle role gets a new password. The old role keeps working.
   - Redis: each service user (`api`, `ocpp`, `ocpi`, `worker`, `css`) gets a second password (`ACL SETUSER <user> >new`). The old password keeps working.
3. The job writes the new URLs to the Secret `<fullname>-credentials` and restarts the api, ocpp, ocpi, worker and css Deployments (a rolling restart, like `kubectl rollout restart`).
4. When every rollout completes, it waits `revokeDelaySeconds` (default 120) for terminating pods, then removes the old credentials: the previous PostgreSQL role loses its password, and each Redis user keeps only the new one (`resetpass`).
5. With `database.rotateOwner` (default on) it changes the owner password (the role in `secrets.databaseUrl`), which only the migrate and seed jobs use.

A run that fails before step 4 leaves the old credentials valid, and the pods keep running. The next run finishes an unfinished rollout before it rotates again. New PostgreSQL passwords are sent as SCRAM-SHA-256 verifiers, so the plain password never reaches the server or its logs. Run one rotation now with `kubectl create job --from=cronjob/<fullname>-credential-rotation rotate-now -n <namespace>`.

**The credentials Secret.** When you enable rotation, a `pre-install`/`pre-upgrade` hook copies `DATABASE_URL` and the `REDIS_URL_*` keys of the enabled services into `<fullname>-credentials` (`DATABASE_URL`, `MIGRATE_DATABASE_URL`, `REDIS_URL_*`). Helm never renders this Secret, so an upgrade cannot put back a password the job has rotated away. From then on it is the source of truth: the services read `DATABASE_URL` and their `REDIS_URL_*` from it, the migrate and seed jobs read `MIGRATE_DATABASE_URL`, and later changes to `secrets.databaseUrl` or `secrets.redisUrls` are ignored. The hook only adds keys that are missing, for example when you enable a service. `helm uninstall` keeps the Secret; `scripts/uninstall.sh` deletes it.

| Parameter | Default | Description |
|-----------|---------|-------------|
| `credentialRotation.enabled` | `false` | Create the credentials Secret and the rotation CronJob |
| `credentialRotation.schedule` | `0 3 1 * *` | Cron schedule |
| `credentialRotation.timeZone` | `""` | IANA time zone of the schedule (empty: the controller's zone) |
| `credentialRotation.suspend` | `false` | Pause the schedule |
| `credentialRotation.rolloutTimeoutSeconds` | `900` | Time each Deployment has to finish its rollout (60 or more) |
| `credentialRotation.revokeDelaySeconds` | `120` | Wait after the rollouts before the old credentials are removed |
| `credentialRotation.database.enabled` | `true` | Rotate the PostgreSQL credentials |
| `credentialRotation.database.appUser` | `evtivity_app` | First alternating login role (the second is `<appUser>_clone`) |
| `credentialRotation.database.groupRole` | `evtivity_app_group` | Role that holds the application privileges |
| `credentialRotation.database.rotateOwner` | `true` | Also rotate the owner password |
| `credentialRotation.database.admin.user` | `postgres` | PostgreSQL admin user (superuser, or CREATEROLE with ADMIN on `groupRole`) |
| `credentialRotation.database.admin.passwordSecret.name` | `""` | Secret with the admin password (required) |
| `credentialRotation.database.admin.passwordSecret.key` | `postgres-password` | Key of the admin password |
| `credentialRotation.redis.enabled` | `true` | Rotate the Redis ACL user passwords |
| `credentialRotation.redis.admin.user` | `default` | Redis admin user (needs `ACL`, `CONFIG GET` and `INFO`) |
| `credentialRotation.redis.admin.passwordSecret.name` | `""` | Secret with the admin password (required) |
| `credentialRotation.redis.admin.passwordSecret.key` | `redis-password` | Key of the admin password |
| `credentialRotation.redis.aclFile.kind` | `Secret` | `Secret` or `ConfigMap` that holds the ACL file Redis loads at start |
| `credentialRotation.redis.aclFile.name` | `""` | Its name (required for the bundled Bitnami Redis) |
| `credentialRotation.redis.aclFile.key` | `users.acl` | Its key |
| `credentialRotation.resources`, `nodeSelector`, `tolerations`, `affinity` | | Pod settings of the jobs |

**Bundled PostgreSQL and Redis.** `CREDENTIAL_ROTATION=true ./scripts/install.sh`, on a working install with `KEEP_SETTINGS=false` (see [Upgrading](#upgrading)), turns rotation on and sets the admin Secrets (`<release>-postgresql`, `<release>-redis`) and the Redis ACL file. Bitnami Redis rebuilds its ACL file at every start from `<release>-redis-acl` (Secret, chart 27 and later) or `<release>-redis-configuration` (ConfigMap, earlier charts). The job writes the rotated passwords into that object as SHA-256 hashes, so a Redis restart keeps them. It writes both passwords before the switch and only the new one after it, so a restart at any point accepts the credential the pods use. Re-running `bitnami/redis` with the install-time passwords (`helm upgrade` of the Redis release) puts the old passwords back, and the running pods are refused. `scripts/install.sh` takes the current ones. For your own `helm upgrade` of the Redis release, write them into its values first:

```bash
helm get values evtivity-redis -n evtivity -o yaml > redis.yaml
for user in API OCPP OCPI WORKER CSS; do
  kubectl get secret evtivity-credentials -n evtivity -o jsonpath="{.data.REDIS_URL_$user}" | base64 -d; echo
done
```

Each line is `redis://<user>:<password>@<host>`. Put every password into `auth.acl.users` of `redis.yaml`. Then run the `helm upgrade` with `-f redis.yaml` in place of `--reset-then-reuse-values`, and delete the file.

**External PostgreSQL.** Give the job a user that can create roles and grant `groupRole`: a superuser, or a role with `CREATEROLE` that has `ADMIN` on `groupRole` and owns or is granted the owner role (on Amazon RDS, the master user). Store its password in a Secret and set `credentialRotation.database.admin.*`. The admin password itself is not rotated.

**External Redis.** Rotation needs a single primary (ACL changes do not replicate, so the job refuses a primary with replicas, Sentinel or cluster setups) and an admin user that may run `ACL SETUSER`, `ACL GETUSER`, `ACL SAVE`, `CONFIG GET` and `INFO`. The rotated passwords must survive a restart: either Redis loads a writable `aclfile` (the job runs `ACL SAVE`), or you set `credentialRotation.redis.aclFile` to the Secret or ConfigMap it loads at start. Managed caches that manage users through their own API (ElastiCache, Memorystore, Azure Cache) are rotated by their provider: set `credentialRotation.redis.enabled: false`.

**Rotation by another system.** With Vault, External Secrets or a cloud secret manager that rotates the credentials, leave `credentialRotation.enabled: false` and let that system update your `secrets.existingSecret` and restart the Deployments.

**Failure alert.** A failed run shows as a failed Job of the CronJob (`kubectl get jobs -l app.kubernetes.io/component=credential-rotation`) and logs `[rotation] failed: <reason>`. With kube-state-metrics, alert on `kube_job_status_failed{job_name=~"<fullname>-credential-rotation-.*"} > 0`. A run that fails keeps the old credentials valid, so nothing breaks until the cause is fixed and the next run passes.

**Turning rotation on for an existing install.** Upgrade with `credentialRotation.enabled=true` and the admin settings. The hook copies the current credentials, the pods restart once against `<fullname>-credentials`, and nothing rotates until the first scheduled run. At the first run the services move from the owner role to `<appUser>`: they then hold only the privileges of `groupRole` (data, not schema changes), which is all they need, since migrations run as the owner.

**Turning rotation off.** Copy the current credentials back into your values first: `secrets.databaseUrl` from `MIGRATE_DATABASE_URL` and each `secrets.redisUrls.<service>` from `REDIS_URL_<SERVICE>` of `<fullname>-credentials`. The services then log in as the owner again. Then upgrade with `credentialRotation.enabled=false` and delete the Secret.

### Initial Admin User

Created on first install via a `post-install` Helm hook. The user has `mustResetPassword: true` and must set a new password on first login.

| Parameter | Default | Description |
|-----------|---------|-------------|
| `initialAdmin.enabled` | `true` | Create admin user on install |
| `initialAdmin.email` | `admin@evtivity.local` | Admin email |
| `initialAdmin.password` | `admin123` | Initial password (must be changed) |

### Gateway API

Each service gets its own hostname via HTTPRoute, made from `gatewayAPI.domain`:

| Host | Service |
|------|---------|
| `csms.<domain>` | Operator dashboard, and the API under `/v1` |
| `portal.<domain>` | Driver portal, and the API under `/v1` |
| `api.<domain>` | REST API, for the mobile app, API keys, webhooks and bus depot systems |
| `ocpp.<domain>` | OCPP WebSocket |
| `ocpi.<domain>` | OCPI server |

| Value | Meaning |
|-------|---------|
| `gatewayAPI.domain` | Default `evtivity.local` |
| `gatewayAPI.hosts.<service>` | A full host name in place of `<service>.<domain>`. Services: `csms`, `portal`, `api`, `ocpp`, `ocpi` |
| `gatewayAPI.tls.secretName` | TLS Secret in the namespace of the release. Set: HTTPS on port 443, and port 80 only redirects. Empty: HTTP |
| `gatewayAPI.tls.ocppSecretName` | Another certificate for the OCPP host |
| `gatewayAPI.ocppHttpHosts` | Hosts where stations may connect without TLS while the gateway serves HTTPS |
| `gatewayAPI.routes` | The HTTPRoutes. A host `csms`, `portal`, `api`, `ocpp` or `ocpi` becomes its full name. Every other host stays as written |
| `gatewayAPI.gateway.listeners` | Empty: made from the values above. A list of your own replaces them and excludes `tls.secretName` |

The pages call the API under their own host. So their cookies stay on that host, and `api.env.cookieDomain` stays empty. An own `gatewayAPI.routes` needs the rules with the path `/v1` for that, as in `values.yaml`. Without them the pages call the API host, and `api.env.cookieDomain` must name a domain that all three hosts share.

The API host also serves the bus depot interface (VDV 463): depot management systems open a WebSocket to `wss://<api host>/vdv463` (trailing slash optional). The API route (path `/`) carries it, WebSocket upgrades included, so it needs no route of its own. The host of the dashboard carries it too. The API refuses plain `ws://` connections outside development: terminate TLS at the gateway and set `api.env.trustProxy` (see "Behind a Proxy") so the API trusts its `X-Forwarded-Proto`. The interface is off on a fresh install. Turn it on in Settings > Integrations & Features > Bus Depot Systems.

The install script prompts for gateway implementation:

- **Istio** (default): the gateway of the Istio service mesh
- **Envoy Gateway**: Lightweight ingress-only routing

To use an existing Gateway:

```yaml
gatewayAPI:
  gateway:
    create: false
  parentRefs:
    - name: my-gateway
      namespace: gateway-infra
```

### Your Own Domain

`scripts/install.sh` serves the web addresses under your domain with HTTPS. A domain of its own such as `charging.example.com` is best: one DNS record `*.charging.example.com` can hold all names.

1. Prepare the certificate, in one of two ways. It must name `csms.`, `portal.`, `api.`, `ocpp.` and `ocpi.<domain>`.
   - **A TLS Secret of yours:**

     ```bash
     kubectl create namespace evtivity
     kubectl create secret tls evtivity-web-tls --namespace evtivity --cert=fullchain.pem --key=privkey.pem
     ```

   - **cert-manager:** install it and create an issuer. The script requests the certificate. cert-manager renews it, and the gateway takes the new one without a restart.
2. Run the script and answer its questions about the domain and the certificate, or set the variables:

   ```bash
   DOMAIN=charging.example.com TLS_SECRET=evtivity-web-tls ./scripts/install.sh
   DOMAIN=charging.example.com TLS_ISSUER=letsencrypt ./scripts/install.sh
   ```

3. Enter the DNS records that the script prints.

The script stops before it changes anything when the certificate does not exist, has expired or does not name every host. At the end it checks through the gateway that the certificate is presented for the dashboard and the stations and has not expired, that port 80 only redirects and that the API trusts the gateway. It warns when the Secret holds no intermediate certificate.

An upgrade that keeps all settings and names none of the variables below changes nothing about the domain, the routes and the listeners. It only corrects a trusted range that no longer holds the gateway.

| Variable | Use |
|----------|-----|
| `DOMAIN` | The domain. Names that end in `.local`, `.test` or `.internal` need no certificate and are served over HTTP without one |
| `TLS_SECRET` | The TLS Secret, in the namespace of the release |
| `TLS_ISSUER`, `TLS_ISSUER_KIND` | The cert-manager issuer and its kind, `ClusterIssuer` (default) or `Issuer` |
| `CSMS_HOST`, `PORTAL_HOST`, `API_HOST`, `OCPP_HOST`, `OCPI_HOST` | A full host name in place of `<service>.<domain>` |
| `OCPP_CERT_SECRET` | Another certificate for the OCPP host, for example when yours is a wildcard. `none` removes it |
| `OCPP_HTTP_HOSTS` | Host names, separated by commas, where stations may connect without TLS. Default: the OCPP host. `none` turns `ws://` off |
| `GATEWAY_POD_RANGE` | The address range of the pods, when the script cannot find it. The API and the OCPP server believe the forwarded client address and protocol only from there |
| `COOKIE_DOMAIN` | Only for pages that share their cookies. Leave it unset. An installed cookie domain stays while it contains the new host names |
| `ALLOW_INSECURE_HTTP=true` | Serves an own domain without a certificate. Passwords and sessions then travel readable. It has no effect once the gateway serves HTTPS |

An install that serves HTTPS never goes back to HTTP through the script: browsers refuse HTTP on these hosts for a year (HSTS). For the same reason a `helm rollback` to a revision without HTTPS leaves the pages unreachable in browsers that opened them before.

**Certificate for stations.** Many stations check that the certificate names the OCPP host exactly and refuse a wildcard. OCPP 1.6 stations check the common name (CN): with cert-manager the script asks for the OCPP host as the common name. Some public issuers leave it out; Let's Encrypt keeps it with its profile `classic`.

**An issuer that checks the domain over HTTP (HTTP-01)** needs the DNS records first. A first install goes on without the certificate: port 80 only redirects, and the script prints the records and what is missing. Enter the records, wait until the certificate is ready and run the script again. For a running install the script waits for the certificate before it changes the release, so use an issuer with DNS-01 or a TLS Secret there.

#### Move a Running Install to a Domain

```bash
KEEP_SETTINGS=true DOMAIN=charging.example.com TLS_SECRET=evtivity-web-tls ./scripts/install.sh
```

All other settings stay. The pages are not available while the pods restart, and sessions that run keep charging. The old addresses of the dashboard and the portal stop, so everyone signs in again, unless the old cookie domain contains the new hosts (`.example.com` for `charging.example.com`). Stations keep their old address without TLS (`ws://ocpp.evtivity.local`) until you change them and turn it off with `OCPP_HTTP_HOSTS=none`. Port 8443 keeps its certificate and its CA.

Change by hand what holds an old address: the Company Portal URL in the CSMS, printed QR codes, webhooks and allowed origins at Stripe and Adyen, the sign-in address at the identity provider of SSO, the host lists of reCAPTCHA and Google Maps, the CORS rule of the storage bucket, the server address in the mobile app, OCPI partners and bus depot systems. Users register their passkeys again.

The script replaces the `HTTP` and `HTTPS` listeners and the five routes that earlier instructions told you to write. It stops when `gatewayAPI.routes` holds more than these. To keep a route of your own, write the five hosts by their short names (`csms`, `portal`, `api`, `ocpp`, `ocpi`) as in `values.yaml`, keep your route beside them and remove `gatewayAPI.gateway.listeners`.

#### Without the Script

```yaml
gatewayAPI:
  domain: charging.example.com
  tls:
    secretName: evtivity-web-tls
  ocppHttpHosts: [ocpp] # stations without TLS, leave it out when there are none
api:
  env:
    trustProxy: "10.244.0.0/16" # the range of the gateway pods
ocpp:
  env:
    trustedProxyCidrs: "10.244.0.0/16"
```

### OCPP TLS

Enabled by default. Creates a LoadBalancer service on port 8443 for direct station connections with TLS. Supports SP3 mTLS (client certificate authentication) alongside SP0-SP2 stations on the same port.

The install script generates self-signed certificates automatically. The server certificate keeps `CN=EVtivity OCPP Server` and lists the names stations connect to as subjectAltName entries, so stations that verify the hostname accept it:

- `ocpp-tls.<domain>` and the OCPP host. Port 8443 has a load balancer of its own with another address, so it needs a DNS name of its own: point `ocpp-tls.<domain>` to it. Set `OCPP_TLS_HOSTS` (comma-separated DNS names) to use other names.
- The IP addresses in `OCPP_TLS_IPS` (comma-separated), for stations that connect to the TLS LoadBalancer by IP.
- The in-cluster OCPP Service names (`<release>-ocpp`, `<release>-ocpp.<namespace>`, `.svc`, `.svc.cluster.local`), used by the simulator.

```bash
OCPP_TLS_HOSTS=ocpp.example.com OCPP_TLS_IPS=203.0.113.10 ./scripts/install.sh
```

A second run keeps the certificate and its CA, so stations and Local Controllers that trust the CA stay connected. On a working install, a run with `KEEP_SETTINGS=false` and `OCPP_TLS_HOSTS` or `OCPP_TLS_IPS` creates a new CA and certificate: install the new CA on the stations and controllers afterwards.

Check the names with `kubectl get secret evtivity-ocpp-tls -n evtivity -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -text`.

To use your own certificates:

```yaml
ocpp:
  tls:
    enabled: true
    certSecret: my-ocpp-tls-secret
```

The Secret must contain `tls.crt`, `tls.key` and `ca.crt`, the CA of the client certificates you sign yourself. When the CSMS signs all of them, leave `ca.crt` out and set `ocpp.tls.clientCa: false`. Never do that while a station has a client certificate of your own CA: it could not connect any more.

### Traffic Between the Services

By default the traffic between the services inside the cluster is neither encrypted nor restricted. Each gateway has its own option. Both are off by default, and `scripts/install.sh` asks for them.

| Gateway | Option | Encrypts | Refuses callers that a service does not need |
|---------|--------|----------|----------------------------------------------|
| Istio | `istio.mesh: ambient` (`ENCRYPT_TRAFFIC=true`) | Yes | Yes |
| Envoy Gateway | `networkPolicy.enabled: true` (`NETWORK_POLICY=true`) | No | Yes, if the cluster network enforces NetworkPolicies |

Both use the same list of connections:

| Service | Port | Allowed callers |
|---------|------|-----------------|
| api | 7102 | Gateway, portal, worker |
| api, metrics | 9091 | Prometheus |
| ocpp | 7103 | Gateway, simulator, worker |
| ocpp, TLS | 8443 | Everyone. Stations bring their own TLS |
| ocpi | 7104 | Gateway, OCPI simulators |
| OCPI simulators | 7105, 7106 | ocpi |
| csms, portal | 7100, 7101 | Gateway |
| worker, metrics | 9092 | Prometheus |
| worker, conformance test responder | Port of `worker.env.octtOcspResponderUrl` | ocpp |
| Prometheus | 9090 | Grafana |
| Loki | 3100 | Grafana, Alloy |
| PostgreSQL (bundled) | 5432 | api, ocpp, ocpi, worker, simulator, migration, seed jobs, credential rotation |
| Redis (bundled) | 6379 | api, ocpp, ocpi, worker, simulator, ACL sync, credential rotation |

- Kubernetes health checks and `kubectl port-forward` keep working.
- The rules cover only the pods of this release and the bundled PostgreSQL and Redis. For an external PostgreSQL or Redis use TLS.
- To admit another caller, such as your own Prometheus or a database backup job, add an `AuthorizationPolicy` or a `NetworkPolicy` of your own for that service. The rules add up.

#### Encryption with Istio

`istio.mesh: ambient` uses the [ambient mode](https://istio.io/latest/docs/ambient/overview/) of Istio: one proxy per node (`ztunnel`) encrypts the traffic, and the pods stay as they are. The cluster needs istiod with the ambient profile, the Istio CNI plugin and ztunnel. On a cluster without Istio the script installs all of them (`ISTIO_VERSION`, default 1.32.2) and sets the platform value for minikube, GKE, k3s, k3d and MicroK8s (`ISTIO_PLATFORM` overrides it). See the [platform requirements of Istio](https://istio.io/latest/docs/ambient/install/platform-prerequisites/) for EKS, OpenShift and Cilium.

With the option on, every component runs under a service account of its own, `<release>-<component>`. Move image pull secrets or cloud permissions that you attached to the service account `default` to these accounts first. The pods keep these accounts when you turn the encryption off again, and the accounts stay in the namespace. `scripts/uninstall.sh` deletes them.

##### Turn It On or Off

A pod outside the mesh cannot reach a pod that accepts encrypted connections only. So a running install changes in two steps, in both directions. `scripts/install.sh` does both, together with the databases, when you answer no to "Upgrade and keep all settings?". It turns a protection off only when you type `turn off` or set `ENCRYPT_TRAFFIC=false`. To keep all settings, use Helm 3.14 or later. The package address with its version works in place of `.`:

With credential rotation on, the command for Redis would put the passwords of the installation back, and the running pods would be refused. Use the values file with the current passwords from [Credential Rotation](#credential-rotation) ("Bundled PostgreSQL and Redis"), or the script.

```bash
# On only, before step 1: put the bundled databases into the mesh. Each restarts once.
helm upgrade evtivity-postgresql postgresql --repo https://charts.bitnami.com/bitnami --version 18.12.4 \
  -n evtivity --reset-then-reuse-values --wait --set primary.networkPolicy.enabled=false \
  --set 'primary.podLabels.istio\.io/dataplane-mode=ambient'
helm upgrade evtivity-redis redis --repo https://charts.bitnami.com/bitnami --version 25.5.3 \
  -n evtivity --reset-then-reuse-values --wait --set networkPolicy.enabled=false \
  --set 'master.podLabels.istio\.io/dataplane-mode=ambient'

# Step 1: every pod in the mesh, nothing refused yet. Wait until no old pod runs.
helm upgrade evtivity . -n evtivity --reset-then-reuse-values \
  --set istio.mesh=ambient --set istio.peerAuthentication.mode=PERMISSIVE
kubectl rollout status deployment -n evtivity -l app.kubernetes.io/part-of=evtivity-csms

# Step 2, on: refuse unencrypted connections and unknown callers
helm upgrade evtivity . -n evtivity --reset-then-reuse-values --set istio.peerAuthentication.mode=STRICT

# Step 2, off: take the pods out of the mesh
helm upgrade evtivity . -n evtivity --reset-then-reuse-values \
  --set istio.mesh=none --set istio.peerAuthentication.mode=STRICT
```

Choose a quiet time to turn it on. The bundled PostgreSQL and Redis restart once, because a pod joins the mesh for good only with a new label. For about a minute (40 seconds in our test) the dashboard, the driver portal and the API show errors, and a station cannot check an RFID card. Sessions that run keep charging. The two steps themselves roll the pods like any upgrade: stations reconnect once in step 1. An external PostgreSQL and Redis are not touched.

Turning it off leaves the databases in the mesh, so they do not restart: without rules they accept every connection, as before. Keep ztunnel running as long as they are there. To take them out, run the commands for the databases again with `dataplane-mode=none`.

Later upgrades keep the option. The chart refuses the upgrade when you skip step 1, and it refuses `STRICT` while a bundled database is outside the mesh. `helm template` and Argo CD cannot read the cluster, so there the check does not run.

`helm rollback` runs no check. Roll back to a revision without encryption freely. To return to a revision with `STRICT` from one without encryption, run the two steps instead.

The network policy of the Bitnami charts refuses the tunnel port 15008 of the mesh, so the commands above turn it off. Do the same for a PostgreSQL or Redis that you installed yourself.

##### Add the Ambient Parts to an Existing Istio

The script never changes an Istio it finds. It stops when the ambient parts are missing. It also names an Istio older than 1.32.2 (1.31.6 in the 1.31 line), which misses security fixes for the rules between the services, and asks before it goes on. `ACCEPT_OLD_ISTIO=true` skips the question. [Upgrade Istio](https://istio.io/latest/docs/setup/upgrade/) first. Add them with the version you run, and with `--set global.platform=<platform>` where Istio asks for it:

```bash
CHARTS="--repo https://blob.istio.io/istio-release/charts --version <your version> -n istio-system --wait"
helm upgrade istiod istiod $CHARTS --reuse-values --set profile=ambient \
  --set gateways.seccompProfile.type=RuntimeDefault
helm install istio-cni cni $CHARTS --set profile=ambient
helm install ztunnel ztunnel $CHARTS
kubectl rollout restart deployment -n evtivity -l gateway.istio.io/managed
```

#### Network Policies with Envoy Gateway

`networkPolicy.enabled: true` renders one ingress `NetworkPolicy` per service. The chart refuses it together with `istio.enabled: true`. It restarts no pod.

Many clusters accept network policies and ignore them: the network plugin must enforce them (Calico, Cilium, GKE Dataplane V2, EKS with network policies turned on; not the default network of minikube). `scripts/install.sh` tries a refused connection after the install and warns you when it gets through.

The rules admit the proxy pods of Envoy Gateway in the namespace `envoy-gateway-system`. For another gateway, name where it connects from:

```yaml
networkPolicy:
  enabled: true
  gatewayFrom:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: ingress-nginx
```

The Bitnami PostgreSQL and Redis charts render a network policy that admits everyone on the database port. Network policies add up, so the script turns theirs off. To turn the policies on for a working install and keep all settings (off: `false` in the last command):

With credential rotation on, the command for Redis would put the passwords of the installation back, and the running pods would be refused. Use the values file with the current passwords from [Credential Rotation](#credential-rotation) ("Bundled PostgreSQL and Redis"), or the script.

```bash
helm upgrade evtivity-postgresql postgresql --repo https://charts.bitnami.com/bitnami --version 18.12.4 \
  -n evtivity --reset-then-reuse-values --set primary.networkPolicy.enabled=false
helm upgrade evtivity-redis redis --repo https://charts.bitnami.com/bitnami --version 25.5.3 \
  -n evtivity --reset-then-reuse-values --set networkPolicy.enabled=false
helm upgrade evtivity . -n evtivity --reset-then-reuse-values --set networkPolicy.enabled=true
```

### Monitoring

Disabled by default. When enabled, deploys Prometheus, Grafana, Loki, and Alloy with persistent storage.

```yaml
monitoring:
  enabled: true
  grafana:
    adminPassword: "<a strong password>"
  loki:
    enabled: true
  alloy:
    enabled: true
```

`monitoring.grafana.adminPassword` is required while monitoring is on: the chart stores it in the Secret `<release>-grafana` and refuses to render without it.

**Alert emails.** Set `monitoring.grafana.smtp` (`host`, `port`, `username`, `password`, `fromAddress`, `fromName`) to the mail server that sends them. Without a host Grafana sends no email. Set the recipients in Grafana under **Alerting > Contact points**: the chart installs the alert rules, never a recipient. The first start after an upgrade from a chart that installed one removes it once (init container `unlock-recipients`), so the recipients become editable.

Grafana provisions Prometheus and Loki datasources with pre-built dashboards (system metrics, business metrics, load management, alerts, logs). Prometheus scrapes the API (`<release>-api:9091`) and the worker (`<release>-worker`, port `worker.env.metricsPort`, default 9092: BullMQ queue depth per queue and state). Both Services are ClusterIP; the worker Service and the worker's `WORKER_METRICS_PORT` exist only while monitoring is on (the endpoint does not listen without it).

### Pod Security

Every workload runs as a non-root user with a read-only root filesystem, `RuntimeDefault` seccomp, no privilege escalation and all capabilities dropped, so the namespace can enforce the Pod Security `restricted` profile. Each pod gets an `emptyDir` on `/tmp` (and Grafana on `/var/log/grafana`). The node images run as UID 1000, the CSMS and portal (`nginx-unprivileged`) as 101, Grafana 472, Prometheus 65534, Loki 10001, Alloy 473. With Istio the gateway pod runs in the same namespace and meets the profile once istiod has `gateways.seccompProfile.type=RuntimeDefault`. The install script sets it for a new Istio.

No pod mounts a Kubernetes service account token unless it calls the Kubernetes API. Every pod sets `automountServiceAccountToken: false`, except Alloy (pod discovery and log tailing), the credentials init and Redis ACL sync hooks and the credential rotation CronJob, which run as their own ServiceAccount with a Role or ClusterRole and opt in on their pod spec. The chart ServiceAccounts set `automountServiceAccountToken: false`. The chart CI check `scripts/render-checks.mjs` fails on a pod without the setting.

### Security Headers

The CSMS and portal nginx ConfigMaps send `Content-Security-Policy` (with `frame-ancestors 'none'`), `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff`, `Referrer-Policy: strict-origin-when-cross-origin` and `Strict-Transport-Security` on every page response.

`storage.imgSrc` adds object storage origins to the `img-src` of both policies, so images stored with an S3-compatible provider show. Give space-separated origins, each `scheme://host[:port]` with an optional `*.` wildcard, for example `"https://s3.example.com http://minio.internal.example:9000"`. With path-style requests off, list `<bucket>.<endpoint host>` instead of the endpoint host. AWS S3 needs nothing here. Any other value fails the render.

### Object Storage Settings

| Value | Setting | Notes |
|---|---|---|
| `appSettings.s3.bucket`, `region` | `s3.bucket`, `s3.region` | Bucket and region |
| `appSettings.s3.provider` | `s3.provider` | `s3` (AWS S3), `s3-compatible` (MinIO, Wasabi and the like) or `r2` (Cloudflare R2) |
| `appSettings.s3.endpoint` | `s3.endpoint` | Required for `s3-compatible` and `r2`. `s3-compatible`: the origin of an http(s) URL without a path; a public host must use https. `r2`: the S3 API URL of the account, `https://<account id>.r2.cloudflarestorage.com` (or its `.eu`, `.fedramp` or `.us` host); a bucket name after it must equal `appSettings.s3.bucket` |
| `appSettings.s3.forcePathStyle` | `s3.forcePathStyle` | `s3-compatible`: `true` or `false`. `r2` always renders `true` |
| `appSettings.s3.allowedPrivateHosts` | `s3.allowedPrivateHosts` | `s3-compatible` only, at most 20 private hosts the endpoint may name, without scheme or port |

Empty values (`""`, `[]`) keep the value set in Settings > Integrations > S3. A private endpoint host must be listed in `allowedPrivateHosts` and may then use http, but browsers block http images when the CSMS or portal is served over https, so use https there too. Unroutable and cloud metadata addresses (such as `169.254.169.254` and `fd00:ec2::254`) are refused even when listed. The access keys are entered in the dashboard or through `appSettings.sensitive.s3AccessKeyId` and `s3SecretAccessKey`. An S3-compatible provider and Cloudflare R2 also need `storage.imgSrc` (for R2 the endpoint origin, without the bucket). R2 always uses the region `auto`.

### Refused Values

The chart refuses to render with `api.env.nodeEnv` other than `production`, `ocpp.env.trustedProxyCidrs` or `api.env.trustProxy` containing `0.0.0.0/0`, `::/0` or an IPv6 range that holds every IPv4-mapped address (`::ffff:0.0.0.0/96`, `::/80`), `api.env.corsOrigin` containing `*`, `monitoring.enabled` without `monitoring.grafana.adminPassword` or with `admin` as the password, and on install a `secrets.jwtSecret` or `secrets.settingsEncryptionKey` shorter than 32 characters or equal to a published example value. Generate the secrets with `openssl rand -hex 32`.

### Behind a Proxy

Set `api.env.trustProxy` and `ocpp.env.trustedProxyCidrs` to the gateway pod range. Without them the API sees every request as plain HTTP from the gateway (sign-in cookies get no `Secure` flag, every client shares one rate limit), and the OCPP server counts every station as the gateway address for its per-IP limits (`ocpp.env.maxConnectionsPerIp`, `ocpp.env.maxPendingAuthPerIp`, default 50 authentications in progress per IP). The install notes warn when either is empty or the Gateway has no HTTPS listener. The chart refuses to render with an empty `api.env.trustProxy` while `gatewayAPI.enabled` is true and the Gateway the chart creates has an HTTPS or TLS listener, or the chart uses a Gateway it does not create (`gatewayAPI.gateway.create: false`): set it to the gateway pod range, for example `10.244.0.0/16`.

#### The Address of the Client

The limits per address and the addresses in the audit log need the real address of the client. A Service with `externalTrafficPolicy: Cluster`, the default of Kubernetes, replaces it with the address of a node. When that address is in the trusted range, the API believes the `X-Forwarded-For` header of the client, so a client can invent its address. Otherwise all clients share the limits of one address.

- **New install with Istio:** the script sets `istio.externalTrafficPolicy: Local`, and the gateway keeps the address of the client. Istio 1.26 or later applies it.
- **Existing install with Istio:** an upgrade does not change the Service. The script warns and shows the command: `helm upgrade ... --reset-then-reuse-values --set istio.externalTrafficPolicy=Local`.
- **Envoy Gateway:** uses `Local` by default.

With `Local` connections reach only nodes that run a gateway pod. A load balancer finds these nodes through its health check. Clients that connect to a fixed node address or NodePort reach the gateway only on such a node: there leave the value empty, or run a gateway pod on every node. minikube and other clusters with one node are not affected.

Security profile 3 needs an authority that signs the station certificates: the one of the CSMS (Settings > Security > Charger Certificates), your own in `ca.crt` of `ocpp.tls.certSecret`, or both. Without any the OCPP server refuses profile 3 connections.

### Rate Limiting

```yaml
api:
  env:
    rateLimitMax: 1000
    rateLimitWindow: "1 minute"
```

Fleet member invitations have their own limits. Raise them when a fleet onboards many drivers at once:

```yaml
api:
  env:
    fleetInvitationAddressDailyLimit: 5 # per fleet and email address per 24 hours, 1 to 100
    fleetInvitationUserHourlyLimit: 20 # per sending user per hour, 1 to 10000
    fleetInvitationFleetDailyLimit: 100 # per fleet per 24 hours, 1 to 100000
```

## License

Copyright (c) 2025-2027 EVtivity. All rights reserved. See [LICENSE.md](LICENSE.md) for full terms.
