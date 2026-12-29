#!/usr/bin/env bash
set -euo pipefail

RELEASE="evtivity"
NAMESPACE="evtivity"
CHART_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
source "$CHART_DIR/scripts/lib.sh"
for variable in KEEP_SETTINGS ALLOW_INSECURE_HTTP ACCEPT_OLD_ISTIO ENCRYPT_TRAFFIC NETWORK_POLICY CREDENTIAL_ROTATION REDIS_TLS CSMS_WAIT; do
  yes_no_variable "$variable"
done

generate_secret() {
  openssl rand -base64 32 | tr -d '/+=' | cut -c1-32
}

# A value of an earlier install, else a new one: a second run must keep the settings key, which the
# stored credentials need, and the passwords that the databases and the running pods use.
# stored_or_new <variable that read_secrets sets> <key>
stored_or_new() {
  local value
  value="$(secret_value "$1" "$2")"
  if [ -n "$value" ]; then printf '%s' "$value"; else generate_secret; fi
}

# Runs an install step without its output and shows the output when the step fails.
quiet() {
  local log="$WORK_DIR/step.log"
  CHANGED=true
  if ! "$@" > "$log" 2>&1; then
    echo "" >&2
    echo "Error: this step failed: $1 $2 ${3:-}" >&2
    tail -n 30 "$log" >&2
    exit 1
  fi
}

# shellcheck source=SCRIPTDIR/domain.sh
source "$CHART_DIR/scripts/domain.sh"

# Each service connects to Redis as its own ACL user. Users, keys, channels and
# commands are in redis/acl-rules.conf. REDIS_PASSWORD stays the password of the
# Redis default (admin) user, which no service uses.
REDIS_ACL_RULES="$CHART_DIR/redis/acl-rules.conf"
REDIS_ACL_USERS="api ocpp ocpi worker css"

# Temporary files (certificates, values with passwords), readable by this user only. The EXIT trap also
# runs when Ctrl+C, a closed terminal or a kill ends the script.
WORK_DIR=$(mktemp -d)
trap 'end_forward; rm -rf "$WORK_DIR"' EXIT

# Own list of Helm repositories: "helm install --repo" fails with "no cached repo found" when a
# repository of the user has no downloaded index.
export HELM_REPOSITORY_CONFIG="$WORK_DIR/helm/repositories.yaml"
export HELM_REPOSITORY_CACHE="$WORK_DIR/helm/cache"

# --- Reading the cluster ---
# Every read that a decision depends on goes through these. It has three results: a value, absent
# (the API server says so), or not readable, which stops the script. A failed read never counts as
# "not there" or "off". Call them on a line of their own: in $( ) or in a condition the stop is lost.
CHANGED=false
unreadable() { # unreadable <what>
  echo "Error: could not read the state of the installed release: $1"
  tail -n 5 "$WORK_DIR/read.log"
  if [ "$CHANGED" = "false" ]; then echo "Nothing was changed."; else echo "Run this script again."; fi
  exit 1
}
# read_cluster <kubectl or helm command...>: sets FOUND, empty when absent. A lookup by name needs
# --ignore-not-found.
read_cluster() {
  : > "$WORK_DIR/read.log"
  if FOUND="$("$@" 2> "$WORK_DIR/read.log")"; then return 0; fi
  FOUND=""
  grep -Eq "the server doesn't have a resource type|release: not found" "$WORK_DIR/read.log" || unreadable "$*"
}
# read_secret <variable> <secret>: its data, base64, as JSON.
read_secret() {
  read_cluster kubectl get secret "$2" --namespace "$NAMESPACE" --ignore-not-found -o 'jsonpath={.data}'
  printf -v "$1" '%s' "$FOUND"
}
# secret_value <variable of read_secret> <key>: the decoded value, or nothing.
secret_value() {
  printf '%s' "${!1:-}" | sed -n "s/.*\"$2\":\"\([^\"]*\)\".*/\\1/p" | base64 --decode
}

# The value of global.platform that Istio's ambient mode needs, from the first node, or nothing.
# ISTIO_PLATFORM overrides it. istio_platform <text of the node>
istio_platform() {
  if [ -n "${ISTIO_PLATFORM:-}" ]; then printf '%s' "$ISTIO_PLATFORM"; return; fi
  case "$1" in
    *'"minikube.k8s.io/'*) case "$1" in *" docker://"*) printf minikube ;; esac ;;
    *" gce://"* | *'"cloud.google.com/gke-'*) printf gke ;;
    k3d-*) printf k3d ;;
    *"+k3s"*) printf k3s ;;
    *'"microk8s.io/'*) printf microk8s ;;
    *'"node.openshift.io/'*) printf openshift ;;
  esac
}

# The certificate commands name SHA-256 and the named curve: the LibreSSL of macOS signs with SHA-1
# and writes out the curve parameters by default, and OpenSSL 3 refuses both.
refused_certificate() {
  kubectl get secret "$1" --namespace "$NAMESPACE" -o 'jsonpath={.data.tls\.crt}' 2>/dev/null |
    base64 --decode 2>/dev/null | openssl x509 -noout -text 2>/dev/null |
    grep -Eiq 'signature algorithm:.*sha1|field type: prime-field'
}

redis_password_of() {
  local var
  var="REDIS_$(echo "$1" | tr '[:lower:]' '[:upper:]')_PASSWORD"
  printf '%s' "${!var}"
}

redis_url_of() {
  local scheme=redis
  [ "$REDIS_TLS" = "true" ] && scheme=rediss
  printf '%s://%s:%s@%s:%s' "$scheme" "$1" "$(redis_password_of "$1")" "$REDIS_HOST" "$REDIS_PORT"
}

# Prints Bitnami Redis values that create one ACL user per line of the rules
# file. Bitnami needs keys, channels and commands as separate fields, and
# defaults an empty keys field to "~*", so a user without keys gets "resetkeys".
redis_acl_values() {
  local keyword name rest tok keys channels commands
  printf 'auth:\n  acl:\n    enabled: true\n    users:\n'
  while read -r keyword name rest; do
    [ "$keyword" = "user" ] || continue
    keys=""
    channels=""
    commands=""
    set -f
    for tok in $rest; do
      case "$tok" in
        "~"* | "%"*) keys="$keys $tok" ;;
        "&"*) channels="$channels $tok" ;;
        *) commands="$commands $tok" ;;
      esac
    done
    set +f
    [ -n "$keys" ] || keys=" resetkeys"
    printf '      - username: "%s"\n' "$name"
    printf '        password: "%s"\n' "$(redis_password_of "$name")"
    printf '        enabled: "on"\n'
    printf '        keys: "%s"\n' "${keys# }"
    printf '        channels: "%s"\n' "${channels# }"
    printf '        commands: "%s"\n' "${commands# }"
  done < "$REDIS_ACL_RULES"
}

# Passwords, keys and URLs that hold a password go to Helm in a file, never as an argument: every user of
# this machine can read the arguments of a running command.
yaml_text() {
  local quote="'"
  printf "'%s'" "${1//$quote/$quote$quote}"
}
csms_secret_values() {
  local user
  printf 'secrets:\n  databaseUrl: %s\n' "$(yaml_text "$DATABASE_URL")"
  printf '  jwtSecret: %s\n' "$(yaml_text "$JWT_SECRET")"
  printf '  settingsEncryptionKey: %s\n  redisUrls:\n' "$(yaml_text "$SETTINGS_ENCRYPTION_KEY")"
  for user in $REDIS_ACL_USERS; do printf '    %s: %s\n' "$user" "$(yaml_text "$(redis_url_of "$user")")"; done
  printf 'monitoring:\n  grafana:\n    adminPassword: %s\n' "$(yaml_text "$GRAFANA_ADMIN_PASSWORD")"
  printf 'initialAdmin:\n  password: %s\n' "$(yaml_text "$ADMIN_PASSWORD")"
}
# password_values <password>: for the charts of PostgreSQL and Redis.
password_values() { printf 'auth:\n  password: %s\n' "$(yaml_text "$1")"; }

echo "Release:   $RELEASE"
echo "Namespace: $NAMESPACE"
echo ""

# --wait: the migration is a pre-install hook, so the pods start on a migrated
# schema. It also waits for the ocpp-tls LoadBalancer address: a cluster without
# a load balancer provider (kind, minikube without metallb or tunnel) needs one,
# or CSMS_WAIT=false.
set_wait_args() {
  CSMS_WAIT_ARGS=(--wait --timeout "${CSMS_WAIT_TIMEOUT:-15m}")
  if [ "${CSMS_WAIT:-true}" = "false" ]; then
    CSMS_WAIT_ARGS=()
  elif kubectl config current-context 2>/dev/null | grep -q minikube; then
    echo "On minikube, run 'minikube tunnel' in another terminal now and keep it open:"
    echo "this step waits until the OCPP TLS LoadBalancer has an address."
  fi
}

# old_envoy_gateway <output of helm list>: an installed Envoy Gateway stays, this names an old one.
old_envoy_gateway() {
  local version
  version="$(printf '%s\n' "$1" | sed -n 's/.*gateway-helm-v\{0,1\}\([0-9][0-9.]*\).*/\1/p' | head -n 1)"
  case "$version" in
    1.[0-8] | 1.[0-8].*)
      echo "NOTE: Envoy Gateway $version is installed and gets no more fixes. This script does not change it, because other"
      echo "applications may use it. Upgrade it: https://gateway.envoyproxy.io/docs/install/install-helm/"
      ;;
  esac
}

ISTIOD_IMAGES=(kubectl get deployment -l app=istiod --namespace istio-system
  -o 'jsonpath={.items[*].spec.template.spec.containers[*].image}')
ZTUNNEL_IMAGES=(kubectl get pods -A -l app=ztunnel -o 'jsonpath={.items[*].spec.containers[*].image}')
istio_images() { "${ISTIOD_IMAGES[@]}" && echo && "${ZTUNNEL_IMAGES[@]}"; }
# old_istio <images of istiod and ztunnel>: prints the oldest version among them when it misses security
# fixes that the rules between the services and the gateway need: older than 1.32.2, and not 1.31.6 or
# later of the 1.31 line, which has them too. Prints "unknown" when no image names its version.
old_istio() {
  local version
  version="$(printf '%s\n' "$1" | tr ' ' '\n' | sed -nE 's/.*(pilot|ztunnel)[^:\/]*:v?([0-9]+\.[0-9]+\.[0-9]+).*/\2/p' | sort -V | head -n 1)"
  case "$version" in
    "") echo unknown ;;
    1.31.[0-5]) echo "$version" ;;
    1.31.*) ;;
    *) [ "$(printf '%s\n' 1.32.2 "$version" | sort -V | head -n 1)" = "1.32.2" ] || echo "$version" ;;
  esac
}
# istio_note <what old_istio prints>
istio_note() {
  case "$1" in
    "") return 0 ;;
    unknown) echo "NOTE: the version of the installed Istio is not known. It needs 1.32.2 or later (or 1.31.6 or later of 1.31)." ;;
    *)
      echo "NOTE: Istio $1 is installed and misses security fixes. In versions before 1.32.2 (1.31.6 in the 1.31"
      echo "line) a pod may pass for another service, and rules may not apply."
      ;;
  esac
  echo "This script does not change it, because other applications may use it. Upgrade it:"
  echo "https://istio.io/latest/docs/setup/upgrade/"
}

# check_kubernetes_for_envoy <minor version of Kubernetes>: stops when the cluster is older than the
# chosen Envoy Gateway supports (https://gateway.envoyproxy.io/news/releases/matrix/).
check_kubernetes_for_envoy() {
  local version oldest fits="" needed=0
  [ -n "$1" ] || return 0
  while read -r version oldest; do
    case "$ENVOY_GATEWAY_VERSION" in "${version%.*}".*) needed="$oldest" ;; esac
    if [ -z "$fits" ] && [ "$1" -ge "$oldest" ]; then fits="$version"; fi
  done <<EOF
1.10.1 34
1.9.5 33
1.8.6 32
1.7.5 32
1.6.7 30
1.5.9 30
1.4.6 30
1.3.3 29
1.2.8 28
1.1.4 27
1.0.2 26
EOF
  [ "$1" -lt "$needed" ] || return 0
  stop "Envoy Gateway $ENVOY_GATEWAY_VERSION needs Kubernetes 1.$needed or later and this cluster has 1.$1: update the cluster${fits:+, or set ENVOY_GATEWAY_VERSION=$fits}."
}

PART_OF="app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/part-of=evtivity-csms"

# --- A working install: upgrade only? ---
# KEEP_SETTINGS=true or false skips the question.
read_cluster helm history "$RELEASE" --namespace "$NAMESPACE"
HISTORY="$FOUND"
INSTALLED=false
if printf '%s\n' "$HISTORY" | grep -Eq '[[:space:]](deployed|superseded)[[:space:]]'; then INSTALLED=true; fi

installed_version() {
  kubectl get deployment --namespace "$NAMESPACE" -l "$PART_OF" \
    -o 'jsonpath={.items[0].metadata.labels.app\.kubernetes\.io/version}' 2>/dev/null || true
}

# in_cluster_host <host> <service>: the host is that Service of our namespace, under any of its names.
in_cluster_host() {
  case "$1" in
    "$2" | "$2.$NAMESPACE" | "$2.$NAMESPACE.svc" | "$2.$NAMESPACE.svc.cluster.local") return 0 ;;
    *) return 1 ;;
  esac
}

# One value of the newest revision, chart defaults included: stored_value <pattern in compact JSON>.
stored_value() {
  printf '%s' "$STORED_VALUES" | sed -n "s/.*$1.*/\\1/p"
}
# read_secrets: the keys and passwords of an install, also of a first one that failed. Sets the
# SECRET_ variables and SECRETS_PRESENT, the names of the certificate Secrets that exist.
read_secrets() {
  read_secret SECRET_CHART "$CHART_SECRET"
  read_secret SECRET_CREDENTIALS "${RELEASE}-credentials"
  read_secret SECRET_POSTGRESQL "${RELEASE}-postgresql"
  read_secret SECRET_REDIS "${RELEASE}-redis"
  read_secret SECRET_GRAFANA "${RELEASE}-grafana"
  read_cluster kubectl get secret "${RELEASE}-ocpp-tls" "${RELEASE}-css-tls" "${RELEASE}-redis-tls" --namespace "$NAMESPACE" \
    --ignore-not-found -o name
  SECRETS_PRESENT=" $(printf '%s' "$FOUND" | tr '\n' ' ') "
}
present() { case "$SECRETS_PRESENT" in *" secret/$1 "*) return 0 ;; *) return 1 ;; esac; }

# read_state: what is true in the cluster, for every decision and every message below. What was asked
# for or stored may never have happened. Sets
#   MESH_STATE          off; on; open (begun: a pod or a bundled database is still outside the mesh, or
#                       nothing is refused yet)
#   DATABASES_OUTSIDE   the bundled database pods in use that are not in the mesh
#   DATABASES_INSIDE    true when one of them is
#   POLICY_ON, ROTATION_ON   true or false
#   REDIS_TLS_ON        true when the services connect with rediss://, whatever redisTls.enabled says
#   DATABASE_TLS_ON     true when the database URL asks for TLS (sslmode, ssl)
#   MONITORING_ON, LOGS_ON   true when Grafana, or Loki, is installed
#   HTTPS_ON            true when the gateway serves HTTPS
#   OWN_GATEWAY         true when the release uses a Gateway that this chart did not create
#   CHART_SECRET        the Secret with the keys and URLs: the chart's own, or secrets.existingSecret
#   MESH_STORED, POSTGRES_HOST_STORED, REDIS_HOST_STORED, REDIS_CA_STORED, OCPP_CERT_STORED,
#   OCPP_CLIENT_CA_STORED   values
read_state() {
  local labels protocols name host pods url key
  read_cluster helm get values "$RELEASE" --namespace "$NAMESPACE" --all -o json
  STORED_VALUES="$(printf '%s' "$FOUND" | tr -d '\n')"
  [ -n "$STORED_VALUES" ] || unreadable "helm get values $RELEASE is empty"
  MESH_STORED="$(stored_value '"mesh":"\([a-z]*\)"')"
  POSTGRES_HOST_STORED="$(stored_value '"dependencies":{[^}]*"postgresHost":"\([^"]*\)"')"
  REDIS_HOST_STORED="$(stored_value '"dependencies":{[^}]*"redisHost":"\([^"]*\)"')"
  REDIS_CA_STORED="$(stored_value '"redisTls":{[^}]*"caSecret":"\([^"]*\)"')"
  OCPP_CERT_STORED="$(stored_value '"tls":{"certSecret":"\([^"]*\)",[^}]*"enabled":true,"port":')"
  OCPP_CLIENT_CA_STORED="$(stored_value '"tls":{"certSecret":"[^"]*","clientCa":\(false\),"enabled":true,"port":')"
  CHART_SECRET="$(stored_value '"secrets":{[^}]*"existingSecret":"\([^"]*\)"')"
  CHART_SECRET="${CHART_SECRET:-${RELEASE}-secrets}"

  read_cluster kubectl get gateways.gateway.networking.k8s.io "$RELEASE" --namespace "$NAMESPACE" --ignore-not-found \
    -o 'jsonpath={.spec.listeners[*].protocol}'
  protocols="$FOUND"
  HTTPS_ON=false OWN_GATEWAY=false
  if printf '%s' "$STORED_VALUES" | grep -Eq '"protocol":"(HTTPS|TLS)"' || printf '%s' "$protocols" | grep -Eq 'HTTPS|TLS'; then HTTPS_ON=true; fi
  if printf '%s' "$STORED_VALUES" | grep -Eq '"gateway":\{("annotations":\{[^}]*\},)?"create":false'; then OWN_GATEWAY=true; fi
  read_domain_state
  [ -z "$CERT_NOW" ] || HTTPS_ON=true
  read_cluster kubectl get networkpolicy --namespace "$NAMESPACE" -l "$PART_OF" -o name
  POLICY_ON=false
  [ -z "$FOUND" ] || POLICY_ON=true
  read_cluster kubectl get cronjob "${RELEASE}-credential-rotation" --namespace "$NAMESPACE" --ignore-not-found -o name
  ROTATION_ON=false
  [ -z "$FOUND" ] || ROTATION_ON=true
  read_cluster kubectl get deployment "${RELEASE}-grafana" "${RELEASE}-loki" --namespace "$NAMESPACE" --ignore-not-found -o name
  MONITORING_ON=false LOGS_ON=false
  case "$FOUND" in *"${RELEASE}-grafana"*) MONITORING_ON=true ;; esac
  case "$FOUND" in *"${RELEASE}-loki"*) LOGS_ON=true ;; esac

  read_secrets
  for key in JWT_SECRET SETTINGS_ENCRYPTION_KEY; do
    [ -n "$(secret_value SECRET_CHART "$key")" ] || unreadable "$key in the Secret $CHART_SECRET"
  done
  REDIS_TLS_ON="$(stored_value '"redisTls":{[^}]*"enabled":\(true\)')"
  REDIS_TLS_ON="${REDIS_TLS_ON:-false}"
  url="$(url_in_use REDIS_URL_API)"
  # One URL for all services, up to 0.1.37.
  [ -n "$url" ] || url="$(url_in_use REDIS_URL)"
  case "$url" in
    rediss://*) REDIS_TLS_ON=true ;;
    redis://*) ;;
    *) unreadable "the Redis URL of the api in its Secret" ;;
  esac
  url="$(url_in_use "$(owner_url_key)")"
  [ -n "$url" ] || unreadable "$(owner_url_key) in its Secret"
  DATABASE_OPTIONS=""
  case "$url" in *\?*) DATABASE_OPTIONS="${url#*\?}" ;; esac
  DATABASE_TLS_ON=false
  case "$DATABASE_OPTIONS" in
    *sslmode=disable* | *ssl=false*) ;;
    *ssl*) DATABASE_TLS_ON=true ;;
  esac

  DATABASES_OUTSIDE=""
  DATABASES_INSIDE=false
  for name in postgresql redis; do
    host="$POSTGRES_HOST_STORED"
    [ "$name" = "postgresql" ] || host="$REDIS_HOST_STORED"
    in_cluster_host "$host" "$RELEASE-$([ "$name" = "redis" ] && echo redis-master || echo postgresql)" || continue
    pods="app.kubernetes.io/instance=${RELEASE}-${name},app.kubernetes.io/name=${name}"
    read_cluster kubectl get pods --namespace "$NAMESPACE" -l "$pods,istio.io/dataplane-mode!=ambient" -o name
    [ -z "$FOUND" ] || DATABASES_OUTSIDE="$DATABASES_OUTSIDE${DATABASES_OUTSIDE:+ }$name"
    read_cluster kubectl get pods --namespace "$NAMESPACE" -l "$pods,istio.io/dataplane-mode=ambient" -o name
    [ -z "$FOUND" ] || DATABASES_INSIDE=true
  done

  MESH_STATE=off
  read_cluster kubectl get deployment --namespace "$NAMESPACE" -l "$PART_OF" \
    -o 'jsonpath={.items[*].spec.template.metadata.labels.istio\.io/dataplane-mode}'
  labels="$FOUND"
  case "$labels" in *ambient*) ;; *) return 0 ;; esac
  MESH_STATE=open
  read_cluster kubectl get peerauthentication "${RELEASE}-api" --namespace "$NAMESPACE" --ignore-not-found \
    -o 'jsonpath={.spec.mtls.mode}'
  [ "$FOUND" = "STRICT" ] || return 0
  read_old_pods
  [ -z "$FOUND$DATABASES_OUTSIDE" ] || return 0
  MESH_STATE=on
}
read_old_pods() {
  read_cluster kubectl get pods --namespace "$NAMESPACE" -l "$PART_OF,istio.io/dataplane-mode!=ambient" \
    --field-selector=status.phase=Running -o name
}

# Waits until every pod of the release runs in the mesh, so that no rule can cut an old one off.
wait_for_mesh() {
  local waited=0
  kubectl rollout status deployment -l "$PART_OF" --namespace "$NAMESPACE" --timeout=15m
  while read_old_pods; [ -n "$FOUND" ]; do
    if [ "$waited" -ge 600 ]; then
      echo "Error: old pods are still running, so the traffic between the services is not protected yet."
      echo "Every connection still works. Run this script again to finish."
      exit 1
    fi
    sleep 5
    waited=$((waited + 5))
  done
}

# The two ways out of an encryption that is on in part.
unfinished_encryption() {
  if [ -n "$DATABASES_OUTSIDE" ]; then
    echo "Error: the traffic between the services is only encrypted in part. Not in the mesh: $DATABASES_OUTSIDE."
  else
    echo "Error: the traffic between the services is not protected yet."
  fi
  echo "Finish with one of these:"
  echo "  on:  KEEP_SETTINGS=false ENCRYPT_TRAFFIC=true bash $0"
  echo "  off: KEEP_SETTINGS=false ENCRYPT_TRAFFIC=false bash $0"
  echo "or, to keep the settings that you added outside this script: README, \"Turn It On or Off\"."
  exit 1
}

# report_protection <true: the encryption was asked for>: the last word of a run, from the cluster.
report_protection() {
  read_state
  if [ "$MESH_STATE" = "on" ]; then
    echo "Traffic between the services: encrypted, and each service accepts only the callers it needs."
  elif [ "$1" = "true" ]; then
    unfinished_encryption
  elif [ "$POLICY_ON" = "true" ]; then
    echo "Traffic between the services: not encrypted, restricted by network policies."
  else
    echo "Traffic between the services: not encrypted and not restricted."
  fi
}

# url_in_use <key, for example REDIS_URL_API>: from the credentials Secret with credential rotation,
# else from the chart's.
url_in_use() {
  if [ "$ROTATION_ON" = "true" ]; then secret_value SECRET_CREDENTIALS "$1"; else secret_value SECRET_CHART "$1"; fi
}
# url_part <key> <1 user, 2 password, 3 database>.
url_part() {
  url_in_use "$1" | sed -nE "s#^[a-z]+://([^:@/]*):([^@/]*)@[^/]*/?([^?]*).*\$#\\$2#p"
}
owner_url_key() { if [ "${ROTATION_ON:-false}" = "true" ]; then echo MIGRATE_DATABASE_URL; else echo DATABASE_URL; fi; }

# installed_value <variable>: what the installed release has for a variable of this script.
installed_value() {
  local value
  case "$1" in
    ENCRYPT_TRAFFIC) if [ "$MESH_STATE" = "off" ] && [ "$MESH_STORED" != "ambient" ]; then echo false; else echo true; fi ;;
    NETWORK_POLICY) echo "$POLICY_ON" ;;
    CREDENTIAL_ROTATION) echo "$ROTATION_ON" ;;
    REDIS_TLS) echo "$REDIS_TLS_ON" ;;
    POSTGRES_HOST) echo "$POSTGRES_HOST_STORED" ;;
    REDIS_HOST) echo "$REDIS_HOST_STORED" ;;
    POSTGRES_PORT) stored_value '"dependencies":{[^}]*"postgresPort":"\{0,1\}\([0-9]*\)' ;;
    REDIS_PORT) stored_value '"dependencies":{[^}]*"redisPort":"\{0,1\}\([0-9]*\)' ;;
    POSTGRES_USER) url_part "$(owner_url_key)" 1 ;;
    POSTGRES_PASSWORD) url_part "$(owner_url_key)" 2 ;;
    POSTGRES_DB) url_part "$(owner_url_key)" 3 ;;
    REDIS_PASSWORD) secret_value SECRET_REDIS redis-password ;;
    REDIS_*_PASSWORD) value="${1#REDIS_}"; url_part "REDIS_URL_${value%_PASSWORD}" 2 ;;
    JWT_SECRET | SETTINGS_ENCRYPTION_KEY) secret_value SECRET_CHART "$1" ;;
    GRAFANA_ADMIN_PASSWORD) secret_value SECRET_GRAFANA admin-password ;;
  esac
}
# Variables of the full setup. An upgrade that keeps all settings applies none of them.
SETUP_VARIABLES="ENCRYPT_TRAFFIC NETWORK_POLICY CREDENTIAL_ROTATION REDIS_TLS REDIS_TLS_ISSUER REDIS_TLS_ISSUER_KIND
  REDIS_TLS_CA_SECRET OCPP_TLS_HOSTS OCPP_TLS_IPS POSTGRES_HOST POSTGRES_PORT POSTGRES_USER POSTGRES_PASSWORD
  POSTGRES_DB REDIS_HOST REDIS_PORT REDIS_PASSWORD REDIS_API_PASSWORD REDIS_OCPP_PASSWORD REDIS_OCPI_PASSWORD
  REDIS_WORKER_PASSWORD REDIS_CSS_PASSWORD JWT_SECRET SETTINGS_ENCRYPTION_KEY GRAFANA_ADMIN_PASSWORD
  POSTGRES_CHART_VERSION REDIS_CHART_VERSION ISTIO_VERSION ISTIO_PLATFORM ENVOY_GATEWAY_VERSION"
refuse_other_values() {
  local name
  for name in $SETUP_VARIABLES; do
    [ -n "${!name:-}" ] && [ "${!name}" != "$(installed_value "$name")" ] || continue
    echo "Error: $name is set to a value that the installed release does not have, and an upgrade that keeps all"
    echo "settings does not change it. Unset it to upgrade only. To change it, go through the full setup, which resets"
    echo "the settings that you added outside this script: KEEP_SETTINGS=false $name=... bash $0"
    echo "Nothing was changed."
    exit 1
  done
}

if [ "$INSTALLED" = "true" ]; then
  [ -n "${KEEP_SETTINGS:-}" ] || KEEP_SETTINGS="$(ask_yes_no "Upgrade and keep all settings?" y)"
  if [ "$KEEP_SETTINGS" = "true" ]; then
    helm_version="$(helm version --template '{{.Version}}' | sed 's/^v//')"
    if [ "$(printf '%s\n' 3.14.0 "$helm_version" | sort -V | head -n 1)" != "3.14.0" ]; then
      echo "Error: an upgrade that keeps all settings needs Helm 3.14 or later. This is Helm $helm_version."
      echo "Update Helm and run this script again. Nothing was changed."
      exit 1
    fi
    read_state
    refuse_other_values
    if [ "$OWN_GATEWAY" = "true" ] && [ "$DOMAIN_ASKED" = "true" ]; then
      stop "the installed release uses a Gateway of your own, whose listeners decide the domain and the certificate."
    elif [ "$DOMAIN_ASKED" = "true" ]; then
      refuse_other_lists short
      resolve_domain false
      certificate_for_running_install
    else
      keep_domain
    fi
    domain_values
    # Helm takes the values of the last revision that succeeded, so an encryption that was turned on
    # is named here. This path does not touch the databases, so it cannot move them into the mesh.
    STATE_ARGS=()
    ENCRYPTED="$(installed_value ENCRYPT_TRAFFIC)"
    if [ "$ENCRYPTED" = "true" ]; then
      if [ "$MESH_STATE" = "off" ] || [ -n "$DATABASES_OUTSIDE" ]; then unfinished_encryption; fi
      STATE_ARGS=(--set istio.enabled=true --set istio.mesh=ambient --set istio.peerAuthentication.mode=STRICT)
      if [ "$MESH_STATE" = "open" ]; then
        echo "The encryption between the services was not finished. This run finishes it."
        wait_for_mesh
      fi
    fi
    before="$(installed_version)"
    set_wait_args
    CHANGED=true
    helm upgrade "$RELEASE" "$CHART_DIR" --namespace "$NAMESPACE" --reset-then-reuse-values \
      ${DOMAIN_ARGS[@]+"${DOMAIN_ARGS[@]}"} \
      ${STATE_ARGS[@]+"${STATE_ARGS[@]}"} \
      ${CSMS_WAIT_ARGS[@]+"${CSMS_WAIT_ARGS[@]}"}
    echo ""
    echo "EVtivity CSMS upgraded: ${before:-unknown} -> $(installed_version)"
    report_protection "$ENCRYPTED"
    old_envoy_gateway "$(helm list -n envoy-gateway-system 2>/dev/null || true)"
    if [ "$(stored_value '"gatewayClassName":"\([^"]*\)"')" = "istio" ]; then
      images="$(istio_images 2>/dev/null || true)"
      [ -z "$images" ] || istio_note "$(old_istio "$images")"
    fi
    if [ "$DOMAIN_ASKED" = "true" ]; then
      OCPP_TLS_SECRET="${OCPP_CERT_STORED:-${RELEASE}-ocpp-tls}"
      show_addresses
      if [ "$HOSTS_CHANGED" = "true" ]; then moved_list; fi
    elif [ "$HAND_WRITTEN" = "true" ] && [ "$OWN_GATEWAY" = "false" ] && [ "$NOW_csms" = "csms.$DEFAULT_DOMAIN" ] && [ "$HTTPS_ON" = "false" ]; then
      echo "The web addresses end in $DEFAULT_DOMAIN. For a domain of your own with HTTPS: README, \"Your Own Domain\" (DOMAIN=...)."
    fi
    client_address_note
    if [ "$OWN_GATEWAY" = "false" ] && { [ "$HTTPS_ON" = "true" ] || [ -n "$WEB_CERT" ]; }; then check_https; fi
    exit 0
  fi
  read_state
  if [ "$OWN_GATEWAY" = "true" ]; then
    echo "Error: the installed release uses a Gateway of your own, and this script would set up its own gateway."
    echo "Run it again and keep all settings, or change single values with helm upgrade --reset-then-reuse-values."
    echo "Nothing was changed."
    exit 1
  fi
  refuse_other_lists none
  echo "The script sets up everything again: settings that you added outside this script are reset."
  echo ""
fi

if [ "$INSTALLED" = "false" ]; then
  MESH_STATE=off POLICY_ON=false ROTATION_ON=false REDIS_TLS_ON=false REDIS_CA_STORED="" DATABASES_INSIDE=false
  DATABASE_TLS_ON=false OCPP_CERT_STORED="" OCPP_CLIENT_CA_STORED="" CHART_SECRET="${RELEASE}-secrets" MONITORING_ON=false LOGS_ON=false
  POSTGRES_HOST_STORED="${RELEASE}-postgresql" REDIS_HOST_STORED="${RELEASE}-redis-master"
  HTTPS_ON=false
  fresh_domain_state
  # A first install that failed: its domain is the default of the next run.
  if [ -n "$HISTORY" ]; then
    read_cluster helm get values "$RELEASE" --namespace "$NAMESPACE" --all -o json
    STORED_VALUES="$(printf '%s' "$FOUND" | tr -d '\n')"
    read_domain_state
  fi
  read_secrets
fi
if [ "$ROTATION_ON" = "true" ]; then
  read_cluster kubectl get secret "${RELEASE}-credentials" --namespace "$NAMESPACE" --ignore-not-found \
    -o 'jsonpath={.metadata.annotations.evtivity\.com/rotation-phase}'
  if [ "$FOUND" = "pending-rollout" ]; then
    echo "Error: a credential rotation has not finished. Run this script again after it. Nothing was changed."
    exit 1
  fi
  # The rotation job owns these passwords: another one would lock the running pods out.
  for variable in POSTGRES_PASSWORD REDIS_API_PASSWORD REDIS_OCPP_PASSWORD REDIS_OCPI_PASSWORD REDIS_WORKER_PASSWORD REDIS_CSS_PASSWORD; do
    if [ -n "${!variable:-}" ] && [ "${!variable}" != "$(installed_value "$variable")" ]; then
      echo "Error: $variable differs from the password in use, which credential rotation set. Unset it. Nothing was changed."
      exit 1
    fi
  done
fi

POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-}"
REDIS_PASSWORD="${REDIS_PASSWORD:-$(stored_or_new SECRET_REDIS redis-password)}"
JWT_SECRET="${JWT_SECRET:-$(stored_or_new SECRET_CHART JWT_SECRET)}"
SETTINGS_ENCRYPTION_KEY="${SETTINGS_ENCRYPTION_KEY:-$(stored_or_new SECRET_CHART SETTINGS_ENCRYPTION_KEY)}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-$(generate_secret)}"
GRAFANA_ADMIN_PASSWORD="${GRAFANA_ADMIN_PASSWORD:-$(stored_or_new SECRET_GRAFANA admin-password)}"

POSTGRES_HOST="${POSTGRES_HOST:-}"
POSTGRES_PORT="${POSTGRES_PORT:-5432}"
POSTGRES_DB="${POSTGRES_DB:-evtivity}"
POSTGRES_USER="${POSTGRES_USER:-evtivity}"
REDIS_HOST="${REDIS_HOST:-}"
REDIS_PORT="${REDIS_PORT:-6379}"

# Bitnami chart versions of the bundled PostgreSQL and Redis, tested with this
# chart. Redis 25.5.3 is the newest chart before 27 (no 26 was published). From
# 27.0.0 through 28.3.1 the chart mounts the ACL Secret <release>-redis-acl as a
# subPath file (mounted-etc/users.acl) inside the read-only ConfigMap volume
# mounted at mounted-etc, and the Redis container fails to start ("not a
# directory") when auth.acl.users is set.
POSTGRES_CHART_VERSION="${POSTGRES_CHART_VERSION:-18.12.4}"
REDIS_CHART_VERSION="${REDIS_CHART_VERSION:-25.5.3}"

# Istio version for a cluster without Istio, tested with this chart. Not older than 1.32.2, the
# first 1.32 release without known vulnerabilities.
ISTIO_VERSION="${ISTIO_VERSION:-1.32.2}"

# Envoy Gateway version for a cluster without it, tested with this chart. It needs Kubernetes 1.34.
ENVOY_GATEWAY_VERSION="${ENVOY_GATEWAY_VERSION:-1.10.1}"
ENVOY_GATEWAY_VERSION="${ENVOY_GATEWAY_VERSION#v}"

# --- Select Gateway Implementation ---
echo "Select gateway implementation:"
echo "  1) Istio - gateway of the Istio service mesh (recommended)"
echo "  2) Envoy Gateway - lightweight ingress-only routing"
echo ""
read -r -p "Choice [1]: " GATEWAY_CHOICE
GATEWAY_CHOICE="${GATEWAY_CHOICE:-1}"

case "$GATEWAY_CHOICE" in
  1)
    GATEWAY_CLASS="istio"
    ISTIO_ENABLED="true"
    ;;
  2)
    GATEWAY_CLASS="eg"
    ISTIO_ENABLED="false"
    ;;
  *)
    echo "Invalid choice. Exiting."
    exit 1
    ;;
esac

# --- Protect the traffic between the services? ---
# With Istio: encrypted and restricted (ENCRYPT_TRAFFIC=true or false skips the question).
# With Envoy Gateway: restricted by network policies (NETWORK_POLICY=true or false).
case "${ENCRYPT_TRAFFIC:-false} ${NETWORK_POLICY:-false} $ISTIO_ENABLED" in
  "true false true" | "false true false" | "false false "*) ;;
  *)
    echo "Error: ENCRYPT_TRAFFIC=true needs Istio, NETWORK_POLICY=true needs Envoy Gateway. Nothing was changed."
    exit 1
    ;;
esac

# confirm_off <what> <variable>: a protection that is on goes only with the variable set to false or
# with these words, never with a plain no.
confirm_off() {
  local answer=""
  [ "${!2:-}" != "false" ] || return 0
  read -r -p "$1 is on. Type 'turn off' to turn it off: " answer || true
  [ "$answer" = "turn off" ]
}
ENCRYPTION="The encryption between the services"
RESTRICTION="The restriction by network policies"
if [ "$ISTIO_ENABLED" = "true" ]; then
  if [ "$POLICY_ON" = "true" ] && ! confirm_off "$RESTRICTION" NETWORK_POLICY; then
    echo "The network policies need Envoy Gateway, so it stays. Nothing was changed."
    exit 1
  fi
  NETWORK_POLICY=false
  if [ "$MESH_STATE" = "off" ]; then
    [ -n "${ENCRYPT_TRAFFIC:-}" ] || ENCRYPT_TRAFFIC="$(ask_yes_no "Encrypt the traffic between the services?" n)"
  elif [ -z "${ENCRYPT_TRAFFIC:-}" ]; then
    ENCRYPT_TRAFFIC="$(ask_yes_no "Keep the traffic between the services encrypted?" y)"
    if [ "$ENCRYPT_TRAFFIC" = "false" ]; then
      ENCRYPT_TRAFFIC=""
      if confirm_off "$ENCRYPTION" ENCRYPT_TRAFFIC; then ENCRYPT_TRAFFIC=false; else ENCRYPT_TRAFFIC=true; fi
    fi
  fi
else
  if [ "$MESH_STATE" != "off" ] && ! confirm_off "$ENCRYPTION" ENCRYPT_TRAFFIC; then
    echo "The encryption needs Istio, so it stays. Nothing was changed."
    exit 1
  fi
  ENCRYPT_TRAFFIC=false
  if [ "$POLICY_ON" = "false" ]; then
    [ -n "${NETWORK_POLICY:-}" ] || NETWORK_POLICY="$(ask_yes_no "Restrict the traffic between the services with network policies?" n)"
  elif [ -z "${NETWORK_POLICY:-}" ]; then
    NETWORK_POLICY="$(ask_yes_no "Keep the network policies between the services?" y)"
    if [ "$NETWORK_POLICY" = "false" ]; then
      NETWORK_POLICY=""
      if confirm_off "$RESTRICTION" NETWORK_POLICY; then NETWORK_POLICY=false; else NETWORK_POLICY=true; fi
    fi
  fi
fi
MESH=none
[ "$ENCRYPT_TRAFFIC" = "true" ] && MESH=ambient

# Installed with Helm or with istioctl, which leaves no Helm release, also under a revision name.
ISTIO_INSTALLED=false
NODE=""
if [ "$ISTIO_ENABLED" = "true" ]; then
  read_cluster kubectl get deployment -l app=istiod --namespace istio-system -o name
  [ -z "$FOUND" ] || ISTIO_INSTALLED=true
  if [ "$ISTIO_INSTALLED" = "false" ] && [ "$MESH" = "ambient" ]; then
    read_cluster kubectl get nodes \
      -o 'jsonpath={.items[0].metadata.name} {.items[0].spec.providerID} {.items[0].status.nodeInfo.kubeletVersion} {.items[0].status.nodeInfo.containerRuntimeVersion} {.items[0].metadata.labels}'
    NODE="$FOUND"
  fi
fi

# An Istio without its ambient parts would leave the pods unencrypted or cut off: stop before
# anything changes, and never change an Istio that other applications may use.
if [ "$MESH" = "ambient" ] && [ "$ISTIO_INSTALLED" = "true" ]; then
  missing=""
  read_cluster kubectl get deployment -l app=istiod --namespace istio-system \
    -o 'jsonpath={.items[*].spec.template.spec.containers[*].env[?(@.name=="PILOT_ENABLE_AMBIENT")].value}'
  case "$FOUND" in *true*) ;; *) missing="$missing istiod with the ambient profile," ;; esac
  read_cluster kubectl get pods -A -l k8s-app=istio-cni-node -o name
  [ -n "$FOUND" ] || missing="$missing the Istio CNI plugin,"
  read_cluster kubectl get pods -A -l app=ztunnel -o name
  [ -n "$FOUND" ] || missing="$missing ztunnel,"
  if [ -n "$missing" ]; then
    echo "Error: the Istio of this cluster cannot encrypt the traffic between the services. It misses:${missing%,}."
    echo "Add the ambient parts first (README, \"Add the Ambient Parts to an Existing Istio\"), then run this script again."
    echo "Nothing was changed."
    exit 1
  fi
fi

# ACCEPT_OLD_ISTIO=true skips the question.
if [ "$ISTIO_INSTALLED" = "true" ]; then
  read_cluster "${ISTIOD_IMAGES[@]}"
  images="$FOUND"
  read_cluster "${ZTUNNEL_IMAGES[@]}"
  old="$(old_istio "$images $FOUND")"
  istio_note "$old"
  if [ -n "$old" ] && [ "$old" != "unknown" ] && [ "${ACCEPT_OLD_ISTIO:-false}" != "true" ]; then
    if [ "$(ask_yes_no "Go on with Istio $old?" n)" = "false" ]; then
      echo "Nothing was changed."
      exit 1
    fi
  fi
fi

# --- Domain and certificate ---
# DOMAIN, TLS_SECRET or TLS_ISSUER and the variables in scripts/domain.sh skip the questions.
resolve_domain true
domain_values
# A new Istio gateway keeps the address of the client. One that is installed keeps its setting: see
# client_address_note.
TRAFFIC_POLICY=""
if [ "$ISTIO_ENABLED" = "true" ]; then
  TRAFFIC_POLICY=Local
  [ "$INSTALLED" = "false" ] || [ "$(stored_value '"gatewayClassName":"\([^"]*\)"')" != "istio" ] || TRAFFIC_POLICY="$(stored_value '"externalTrafficPolicy":"\([A-Za-z]*\)"')"
fi

# --- Install bundled PostgreSQL and Redis? ---
# A host set in the environment names an external server, so there is nothing to ask.
bundled_default() { if in_cluster_host "$1" "$RELEASE-$2"; then echo y; else echo n; fi; }
if [ -n "$POSTGRES_HOST" ]; then
  INSTALL_POSTGRES=false
else
  INSTALL_POSTGRES="$(ask_yes_no "Install bundled PostgreSQL?" "$(bundled_default "$POSTGRES_HOST_STORED" postgresql)")"
fi

if [ -n "$REDIS_HOST" ]; then
  INSTALL_REDIS=false
else
  INSTALL_REDIS="$(ask_yes_no "Install bundled Redis?" "$(bundled_default "$REDIS_HOST_STORED" redis-master)")"
fi

# --- Credential rotation (opt in) ---
# CREDENTIAL_ROTATION=true turns on the rotation CronJob (README, "Credential
# Rotation") with the admin credentials of the bundled PostgreSQL and Redis.
# A second run keeps it on, unless the variable is false.
CREDENTIAL_ROTATION="${CREDENTIAL_ROTATION:-$ROTATION_ON}"
if [ "$CREDENTIAL_ROTATION" = "true" ] && { [ "$INSTALL_POSTGRES" != "true" ] || [ "$INSTALL_REDIS" != "true" ]; }; then
  echo "Error: CREDENTIAL_ROTATION=true needs the bundled PostgreSQL and Redis."
  echo "For external servers, set the credentialRotation values yourself (README, Credential Rotation)."
  exit 1
fi

# --- Redis TLS (opt in) ---
# REDIS_TLS=true serves the bundled Redis over TLS. Its certificate comes from
# cert-manager when REDIS_TLS_ISSUER names an issuer (REDIS_TLS_ISSUER_KIND,
# default ClusterIssuer; it must fill ca.crt, as CA and self-signed issuers do),
# else from a self-signed CA made here. Both land in the Secret
# <release>-redis-tls. For an external Redis, REDIS_TLS=true switches the URLs to
# rediss://; set REDIS_TLS_CA_SECRET to a Secret with its CA in ca.crt when the
# certificate is not from a public CA.
if [ -z "${REDIS_TLS:-}" ] && [ "$INSTALL_REDIS" = "true" ]; then
  REDIS_TLS="$(ask_yes_no "Serve the bundled Redis over TLS?" "$(if [ "$REDIS_TLS_ON" = "true" ]; then echo y; else echo n; fi)")"
  if [ "$REDIS_TLS" = "false" ] && [ "$REDIS_TLS_ON" = "true" ]; then
    REDIS_TLS=""
    if confirm_off "TLS to Redis" REDIS_TLS; then REDIS_TLS=false; else REDIS_TLS=true; fi
  fi
fi
REDIS_TLS="${REDIS_TLS:-$REDIS_TLS_ON}"
REDIS_TLS_SECRET="${RELEASE}-redis-tls"
REDIS_TLS_CA_SECRET="${REDIS_TLS_CA_SECRET:-$REDIS_CA_STORED}"
if [ "$REDIS_TLS" = "true" ] && [ "$INSTALL_REDIS" = "true" ]; then
  REDIS_TLS_CA_SECRET="$REDIS_TLS_SECRET"
fi

# --- Install monitoring stack? ---
# The default is what runs now.
yn() { if [ "$1" = "true" ]; then echo y; else echo n; fi; }
MONITORING_ENABLED="$(ask_yes_no "Install monitoring stack (Prometheus + Grafana)?" "$(yn "$MONITORING_ON")")"
LOKI_ENABLED="false"
ALLOY_ENABLED="false"
if [ "$MONITORING_ENABLED" = "true" ]; then
  LOKI_ENABLED="$(ask_yes_no "Also install log aggregation (Loki + Alloy)?" "$(yn "$LOGS_ON")")"
  ALLOY_ENABLED="$LOKI_ENABLED"
fi

# Connection details of external servers. A host set in the environment skips the questions.
if [ "$INSTALL_POSTGRES" = "true" ]; then
  POSTGRES_HOST="${RELEASE}-postgresql"
  if [ "$ROTATION_ON" = "true" ]; then POSTGRES_PASSWORD="$(installed_value POSTGRES_PASSWORD)"; fi
  POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-$(stored_or_new SECRET_POSTGRESQL password)}"
elif [ -z "$POSTGRES_HOST" ]; then
  read -r -p "PostgreSQL host: " POSTGRES_HOST
  read -r -p "PostgreSQL port [$POSTGRES_PORT]: " answer
  POSTGRES_PORT="${answer:-$POSTGRES_PORT}"
  read -r -p "PostgreSQL database [$POSTGRES_DB]: " answer
  POSTGRES_DB="${answer:-$POSTGRES_DB}"
  read -r -p "PostgreSQL user [$POSTGRES_USER]: " answer
  POSTGRES_USER="${answer:-$POSTGRES_USER}"
fi
# in_use <host> <host of the release>: a working install already connects there, so its passwords are known.
in_use() { [ "$INSTALLED" = "true" ] && [ "$1" = "$2" ]; }
if [ -z "$POSTGRES_PASSWORD" ] && in_use "$POSTGRES_HOST" "$POSTGRES_HOST_STORED"; then
  POSTGRES_PASSWORD="$(installed_value POSTGRES_PASSWORD)"
fi
if [ -z "$POSTGRES_PASSWORD" ]; then
  read -r -s -p "Password of PostgreSQL user '$POSTGRES_USER': " POSTGRES_PASSWORD
  echo ""
fi
# The connection options of the URL in use (sslmode) stay, unless POSTGRES_DB names its own.
if [ "$DATABASE_TLS_ON" = "true" ]; then
  if [ "$INSTALL_POSTGRES" = "true" ]; then
    echo "Error: the services connect to PostgreSQL with TLS, which the bundled PostgreSQL does not serve."
    echo "Keep your PostgreSQL, or change the URL with helm upgrade first. Nothing was changed."
    exit 1
  fi
  case "$POSTGRES_DB" in
    *\?*) ;;
    *) POSTGRES_DB="${POSTGRES_DB}?${DATABASE_OPTIONS}" ;;
  esac
fi
DATABASE_URL="postgres://${POSTGRES_USER}:${POSTGRES_PASSWORD}@${POSTGRES_HOST}:${POSTGRES_PORT}/${POSTGRES_DB}"

if [ "$INSTALL_REDIS" = "true" ]; then
  REDIS_HOST="${RELEASE}-redis-master"
elif [ -z "$REDIS_HOST" ]; then
  read -r -p "Redis host: " REDIS_HOST
  read -r -p "Redis port [$REDIS_PORT]: " answer
  REDIS_PORT="${answer:-$REDIS_PORT}"
fi

if [ -z "$POSTGRES_HOST" ] || [ -z "$REDIS_HOST" ]; then
  echo "Error: an external PostgreSQL and Redis each need a host name."
  exit 1
fi

# The password becomes part of a URL.
case "$POSTGRES_PASSWORD" in
  "" | *[!A-Za-z0-9._~%-]*)
    echo "Error: the PostgreSQL password may hold only letters, digits and . _ ~ -"
    echo "Write any other character percent-encoded, for example %40 for @."
    exit 1
    ;;
esac

# The chart refuses shorter keys on a new install. An existing release keeps the keys it has.
if { [ "${#JWT_SECRET}" -lt 32 ] || [ "${#SETTINGS_ENCRYPTION_KEY}" -lt 32 ]; } && [ -z "$HISTORY" ]; then
  echo "Error: JWT_SECRET and SETTINGS_ENCRYPTION_KEY need at least 32 characters each."
  echo "Create one with: openssl rand -hex 32"
  exit 1
fi

# --- Names for the OCPP TLS server certificate ---
# Stations that verify the hostname reject a certificate without a matching
# subjectAltName. Checked here, before anything is installed.
# OCPP_TLS_HOSTS: comma-separated DNS names. Default: ocpp-tls.<domain> and the OCPP host.
# OCPP_TLS_IPS: comma-separated IP addresses (e.g. the TLS LoadBalancer IP).
# The in-cluster OCPP Service names (used by the simulator) are always added.
# With neither set, a second run keeps the certificate of the first one.
# A certificate of your own (ocpp.tls.certSecret) stays the same way, with ocpp.tls.clientCa.
OCPP_TLS_SECRET="${RELEASE}-ocpp-tls"
CSS_TLS_SECRET="${RELEASE}-css-tls"
CSS_TLS=true
# The Secret of this script has ca.crt; one of your own may have none.
OCPP_CLIENT_CA=true
KEEP_OCPP_TLS=false
if [ -z "${OCPP_TLS_HOSTS:-}${OCPP_TLS_IPS:-}" ] && [ "${OCPP_CERT_STORED:-$OCPP_TLS_SECRET}" != "$OCPP_TLS_SECRET" ]; then
  KEEP_OCPP_TLS=true
  OCPP_TLS_SECRET="$OCPP_CERT_STORED"
  OCPP_CLIENT_CA="${OCPP_CLIENT_CA_STORED:-true}"
  # The client certificate of the simulator is made with ours, so it may not exist.
  present "$CSS_TLS_SECRET" || CSS_TLS=false
elif [ -z "${OCPP_TLS_HOSTS:-}${OCPP_TLS_IPS:-}" ] && present "$OCPP_TLS_SECRET" && present "$CSS_TLS_SECRET"; then
  KEEP_OCPP_TLS=true
fi
if [ -z "${OCPP_TLS_HOSTS:-}" ]; then
  # Port 8443 has a load balancer and an address of its own, so it needs a name of its own.
  OCPP_TLS_HOSTS="ocpp-tls.$DOMAIN,$HOST_ocpp"
fi
OCPP_TLS_IPS="${OCPP_TLS_IPS:-}"

OCPP_SAN=""
add_san() {
  if [ -n "$OCPP_SAN" ]; then OCPP_SAN="${OCPP_SAN},"; fi
  OCPP_SAN="${OCPP_SAN}$1"
}
OCPP_SERVICE="${RELEASE}-ocpp"
for name in $(echo "$OCPP_TLS_HOSTS" | tr ',' ' ') "$OCPP_SERVICE" "${OCPP_SERVICE}.${NAMESPACE}" \
  "${OCPP_SERVICE}.${NAMESPACE}.svc" "${OCPP_SERVICE}.${NAMESPACE}.svc.cluster.local"; do
  if ! echo "$name" | grep -Eq '^(\*\.)?[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$'; then
    echo "Invalid OCPP TLS host name: $name"
    exit 1
  fi
  add_san "DNS:$name"
done
for ip in $(echo "$OCPP_TLS_IPS" | tr ',' ' '); do
  if ! echo "$ip" | grep -Eq '^([0-9]{1,3}(\.[0-9]{1,3}){3}|[0-9A-Fa-f:]*:[0-9A-Fa-f:.]*)$'; then
    echo "Invalid OCPP TLS IP address: $ip"
    exit 1
  fi
  add_san "IP:$ip"
done
[ "$KEEP_OCPP_TLS" = "true" ] || echo "OCPP TLS certificate names: $OCPP_SAN"

# --- Redis ACL users: one per service (redis/acl-rules.conf) ---
# Bundled Redis: a second run keeps the passwords in use, else the running pods could not sign in
# until they are replaced. New ones are generated unless REDIS_<USER>_PASSWORD is set.
# External Redis: create the users first (README, "External Redis") and enter
# their passwords, or set REDIS_<USER>_PASSWORD.
for user in $REDIS_ACL_USERS; do
  var="REDIS_$(echo "$user" | tr '[:lower:]' '[:upper:]')_PASSWORD"
  if [ -z "${!var:-}" ] && { [ "$INSTALL_REDIS" = "true" ] || in_use "$REDIS_HOST" "$REDIS_HOST_STORED"; }; then
    printf -v "$var" '%s' "$(installed_value "$var")"
  fi
  if [ -z "${!var:-}" ]; then
    if [ "$INSTALL_REDIS" = "true" ]; then
      printf -v "$var" '%s' "$(generate_secret)"
    else
      # shellcheck disable=SC2229 # var holds the name of the variable to read
      read -r -s -p "Password of Redis user '$user': " "$var"
      echo ""
    fi
  fi
done

echo ""

# The last reads before anything changes.
ENVOY_INSTALLED=false
if [ "$GATEWAY_CLASS" = "eg" ]; then
  read_cluster helm list -A
  ENVOY_RELEASES="$FOUND"
  case "$FOUND" in *"eg "*) ENVOY_INSTALLED=true ;; esac
  if [ "$ENVOY_INSTALLED" = "false" ]; then
    read_cluster kubectl get --raw /version
    check_kubernetes_for_envoy "$(printf '%s' "$FOUND" | sed -n 's/.*"minor": *"\([0-9]*\).*/\1/p')"
  fi
fi
POSTGRES_MEMORY=""
REDIS_VALUES=""
if [ "$INSTALLED" = "true" ]; then
  read_cluster kubectl get statefulset "${RELEASE}-postgresql" --namespace "$NAMESPACE" --ignore-not-found \
    -o 'jsonpath={.spec.template.spec.containers[0].resources.limits.memory}'
  POSTGRES_MEMORY="$FOUND"
  read_cluster helm get values "${RELEASE}-redis" --namespace "$NAMESPACE"
  REDIS_VALUES="$FOUND"
fi

if [ "$INSTALLED" = "true" ]; then certificate_for_running_install; fi

if [ "$GATEWAY_CLASS" = "istio" ]; then
  # --- Install Istio ---
  if [ "$ISTIO_INSTALLED" = "false" ]; then
    echo "Installing Istio..."
    ISTIO_ARGS=(--repo https://blob.istio.io/istio-release/charts --version "$ISTIO_VERSION"
      --namespace istio-system --wait --timeout 5m)
    if [ "$MESH" = "ambient" ]; then
      ISTIO_ARGS+=(--set profile=ambient)
      platform="$(istio_platform "$NODE")"
      if [ "$platform" = "openshift" ]; then
        echo "Error: on OpenShift install Istio in ambient mode first, then run this script again:"
        echo "https://istio.io/latest/docs/ambient/install/platform-prerequisites/"
        exit 1
      fi
      [ -z "$platform" ] || ISTIO_ARGS+=(--set "global.platform=$platform")
    fi
    quiet helm install istio-base base "${ISTIO_ARGS[@]}" --create-namespace
    # The gateway pod runs in our namespace, which may enforce the Pod Security profile restricted.
    quiet helm install istiod istiod "${ISTIO_ARGS[@]}" --set gateways.seccompProfile.type=RuntimeDefault
    if [ "$MESH" = "ambient" ]; then
      quiet helm install istio-cni cni "${ISTIO_ARGS[@]}"
      quiet helm install ztunnel ztunnel "${ISTIO_ARGS[@]}"
    fi
    echo "Istio ready."
  else
    echo "Istio already installed."
  fi
else
  # --- Install Envoy Gateway ---
  if [ "$ENVOY_INSTALLED" = "false" ]; then
    echo "Installing Envoy Gateway..."
    quiet helm install eg oci://docker.io/envoyproxy/gateway-helm \
      --version "v$ENVOY_GATEWAY_VERSION" \
      --namespace envoy-gateway-system \
      --create-namespace \
      --wait --timeout 5m
    echo "Envoy Gateway ready."
  else
    echo "Envoy Gateway already installed."
    old_envoy_gateway "$ENVOY_RELEASES"
  fi
fi

# Ensure Gateway API CRDs are present
read_cluster kubectl get crd gateways.gateway.networking.k8s.io --ignore-not-found -o name
if [ -z "$FOUND" ]; then
  echo "Installing Gateway API CRDs..."
  quiet kubectl apply -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.2.1/standard-install.yaml
  echo "Gateway API CRDs ready."
fi

# The Envoy Gateway chart creates no GatewayClass, and without one the Gateway gets no address.
read_cluster kubectl get gatewayclass "$GATEWAY_CLASS" --ignore-not-found -o name
if [ "$GATEWAY_CLASS" = "eg" ] && [ -z "$FOUND" ]; then
  kubectl apply -f - > /dev/null <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: eg
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
EOF
fi

# The Secrets below need the namespace, also with external databases, where no Helm step made it yet.
read_cluster kubectl get namespace "$NAMESPACE" --ignore-not-found -o name
CHANGED=true
[ -n "$FOUND" ] || kubectl create namespace "$NAMESPACE" > /dev/null
# A new domain that is checked over HTTP cannot have its certificate yet, so a first install goes on.
if [ "$INSTALLED" = "false" ] && [ -n "${TLS_ISSUER:-}" ]; then
  request_certificate
  [ "$CERT_PENDING" = "false" ] || echo "The certificate is not ready yet. The install goes on."
fi

# The bundled PostgreSQL and Redis follow the rules of the CSMS chart. Their own network policy goes:
# it admits everyone on the database port, which would widen those rules, and refuses the tunnel
# port of the mesh.
# Once in the mesh they stay there when the encryption goes: without rules they accept every
# connection, and leaving would restart them once more.
POSTGRES_ARGS=(--set primary.resources.requests.cpu=100m --set primary.resources.requests.memory=256Mi
  --set primary.resources.limits.cpu=750m --set primary.resources.limits.memory=768Mi)
REDIS_RULE_ARGS=()
if [ "$MESH" = "ambient" ] || [ "$DATABASES_INSIDE" = "true" ]; then
  POSTGRES_ARGS+=(--set 'primary.podLabels.istio\.io/dataplane-mode=ambient')
  REDIS_RULE_ARGS+=(--set 'master.podLabels.istio\.io/dataplane-mode=ambient')
fi
if [ "$MESH" = "ambient" ] || [ "$DATABASES_INSIDE" = "true" ] || [ "$NETWORK_POLICY" = "true" ]; then
  POSTGRES_ARGS+=(--set primary.networkPolicy.enabled=false)
  REDIS_RULE_ARGS+=(--set networkPolicy.enabled=false)
fi

# Say before a database restarts that it does, and why.
if [ "$INSTALLED" = "true" ]; then
  restarts=""
  if [ "$MESH" = "ambient" ] && [ -n "$DATABASES_OUTSIDE" ]; then restarts="it joins the mesh"; fi
  if [ "$INSTALL_POSTGRES" = "true" ] && [ -n "$POSTGRES_MEMORY" ] && [ "$POSTGRES_MEMORY" != "768Mi" ]; then
    restarts="$restarts${restarts:+, }PostgreSQL gets more memory"
  fi
  # Its chart restarts it when a password in its values changes, as after a credential rotation.
  if [ "$INSTALL_REDIS" = "true" ] && [ -n "$REDIS_VALUES" ] && [[ "$REDIS_VALUES" != *"$REDIS_API_PASSWORD"* ]]; then
    restarts="$restarts${restarts:+, }Redis takes over the rotated passwords"
  fi
  if [ -n "$restarts" ]; then
    echo "A bundled database restarts now, once: $restarts. The dashboard, the portal and the API show"
    echo "errors for about a minute. Sessions that run keep charging."
  fi
fi

# --- Install PostgreSQL ---
# The Bitnami default allows 192 MB of memory: Kubernetes kills PostgreSQL there during a conformance
# run.
if [ "$INSTALL_POSTGRES" = "true" ]; then
  echo "Installing PostgreSQL..."
  helm repo add bitnami https://charts.bitnami.com/bitnami &>/dev/null || true
  (umask 077 && password_values "$POSTGRES_PASSWORD" > "$WORK_DIR/postgresql-secrets.yaml")
  quiet helm upgrade --install "${RELEASE}-postgresql" bitnami/postgresql \
    --version "$POSTGRES_CHART_VERSION" \
    --namespace "$NAMESPACE" \
    --create-namespace \
    --wait --timeout 5m \
    -f "$WORK_DIR/postgresql-secrets.yaml" \
    --set auth.username="$POSTGRES_USER" \
    --set auth.database="$POSTGRES_DB" \
    --set "primary.initdb.scripts.grant-schema\\.sql=GRANT CREATE ON DATABASE $POSTGRES_DB TO $POSTGRES_USER;" \
    "${POSTGRES_ARGS[@]}"
  echo "PostgreSQL ready."
else
  echo "Skipping bundled PostgreSQL (using $POSTGRES_HOST:$POSTGRES_PORT)."
fi

# --- Redis TLS certificate (bundled Redis, REDIS_TLS=true) ---
REDIS_TLS_ARGS=()
if [ "$REDIS_TLS" = "true" ] && [ "$INSTALL_REDIS" = "true" ]; then
  REDIS_TLS_DNS=(
    "${RELEASE}-redis-master"
    "${RELEASE}-redis-master.${NAMESPACE}"
    "${RELEASE}-redis-master.${NAMESPACE}.svc"
    "${RELEASE}-redis-master.${NAMESPACE}.svc.cluster.local"
    "*.${RELEASE}-redis-headless.${NAMESPACE}.svc.cluster.local"
    "localhost"
  )
  if present "$REDIS_TLS_SECRET"; then
    # Keep the certificate the running Redis serves; a new CA would need a
    # Redis restart before the services trust it.
    echo "Redis TLS certificate exists ($REDIS_TLS_SECRET), keeping it."
  elif [ -n "${REDIS_TLS_ISSUER:-}" ]; then
    echo "Requesting the Redis TLS certificate from cert-manager ($REDIS_TLS_ISSUER)..."
    {
      echo "apiVersion: cert-manager.io/v1"
      echo "kind: Certificate"
      echo "metadata:"
      echo "  name: ${REDIS_TLS_SECRET}"
      echo "  namespace: ${NAMESPACE}"
      echo "spec:"
      echo "  secretName: ${REDIS_TLS_SECRET}"
      echo "  commonName: ${RELEASE}-redis-master"
      echo "  dnsNames:"
      for name in "${REDIS_TLS_DNS[@]}"; do echo "    - \"${name}\""; done
      echo "  ipAddresses:"
      echo "    - 127.0.0.1"
      echo "  issuerRef:"
      echo "    name: ${REDIS_TLS_ISSUER}"
      echo "    kind: ${REDIS_TLS_ISSUER_KIND:-ClusterIssuer}"
    } | kubectl apply -f - > /dev/null
    kubectl wait --for=condition=Ready "certificate/${REDIS_TLS_SECRET}" \
      --namespace "$NAMESPACE" --timeout=3m > /dev/null
    if [ -z "$(kubectl get secret "$REDIS_TLS_SECRET" --namespace "$NAMESPACE" -o jsonpath='{.data.ca\.crt}')" ]; then
      echo "Error: ${REDIS_TLS_SECRET} has no ca.crt. Use a CA or self-signed issuer."
      exit 1
    fi
  else
    echo "Generating the Redis TLS certificate..."
    REDIS_CERT_DIR="$WORK_DIR/redis-tls"
    mkdir -p "$REDIS_CERT_DIR"
    openssl req -x509 -sha256 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -pkeyopt ec_param_enc:named_curve \
      -keyout "$REDIS_CERT_DIR/ca.key" -out "$REDIS_CERT_DIR/ca.crt" \
      -days 3650 -nodes -subj "/CN=EVtivity Redis CA" 2>/dev/null
    openssl req -sha256 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -pkeyopt ec_param_enc:named_curve \
      -keyout "$REDIS_CERT_DIR/tls.key" -out "$REDIS_CERT_DIR/tls.csr" \
      -nodes -subj "/CN=${RELEASE}-redis-master" 2>/dev/null
    {
      printf 'subjectAltName='
      for name in "${REDIS_TLS_DNS[@]}"; do printf 'DNS:%s,' "$name"; done
      printf 'IP:127.0.0.1\n'
      printf 'extendedKeyUsage=serverAuth\n'
    } > "$REDIS_CERT_DIR/san.ext"
    openssl x509 -req -sha256 -in "$REDIS_CERT_DIR/tls.csr" \
      -CA "$REDIS_CERT_DIR/ca.crt" -CAkey "$REDIS_CERT_DIR/ca.key" -CAcreateserial \
      -extfile "$REDIS_CERT_DIR/san.ext" \
      -out "$REDIS_CERT_DIR/tls.crt" -days 3650 2>/dev/null
    kubectl create secret generic "$REDIS_TLS_SECRET" \
      --namespace "$NAMESPACE" \
      --from-file=tls.crt="$REDIS_CERT_DIR/tls.crt" \
      --from-file=tls.key="$REDIS_CERT_DIR/tls.key" \
      --from-file=ca.crt="$REDIS_CERT_DIR/ca.crt" \
      > /dev/null
  fi
  # Clients authenticate with their ACL password, not a client certificate.
  REDIS_TLS_ARGS=(
    --set tls.enabled=true
    --set tls.authClients=false
    --set tls.existingSecret="$REDIS_TLS_SECRET"
    --set tls.certFilename=tls.crt
    --set tls.certKeyFilename=tls.key
    --set tls.certCAFilename=ca.crt
  )
fi

# --- Install Redis ---
if [ "$INSTALL_REDIS" = "true" ]; then
  echo "Installing Redis..."
  # Passwords go into a values file, not auth.acl.userSecret: Bitnami reads that
  # Secret with lookup, which renders the users without a password under
  # helm template or Argo CD.
  (umask 077 && redis_acl_values > "$WORK_DIR/redis-acl.yaml" && password_values "$REDIS_PASSWORD" > "$WORK_DIR/redis-secrets.yaml")
  quiet helm upgrade --install "${RELEASE}-redis" bitnami/redis \
    --version "$REDIS_CHART_VERSION" \
    --namespace "$NAMESPACE" \
    --create-namespace \
    --wait --timeout 5m \
    --set auth.enabled=true \
    --set replica.replicaCount=0 \
    -f "$WORK_DIR/redis-secrets.yaml" \
    -f "$WORK_DIR/redis-acl.yaml" \
    ${REDIS_RULE_ARGS[@]+"${REDIS_RULE_ARGS[@]}"} \
    ${REDIS_TLS_ARGS[@]+"${REDIS_TLS_ARGS[@]}"}
  echo "Redis ready."
else
  echo "Skipping bundled Redis (using $REDIS_HOST:$REDIS_PORT)."
fi

# --- Generate OCPP mTLS and CSS Client Certificates ---
CERT_DIR="$WORK_DIR/certs"
mkdir -p "$CERT_DIR"

# Stations and Local Controllers trust the CA of the first run: a new one would shut them out.
if [ "$KEEP_OCPP_TLS" = "true" ]; then
  echo "OCPP TLS certificate exists ($OCPP_TLS_SECRET), keeping it."
  if refused_certificate "$OCPP_TLS_SECRET"; then
    echo "WARNING: an earlier script on macOS made it in a form (SHA-1, explicit curve parameters) that newer"
    echo "stations and the simulator refuse. For a new one, whose CA every station must then trust, set"
    echo "OCPP_TLS_HOSTS and run this script again without keeping all settings."
  fi
else
echo "Generating OCPP mTLS certificates..."

# CA
openssl req -x509 -sha256 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -pkeyopt ec_param_enc:named_curve \
  -keyout "$CERT_DIR/ca-key.pem" -out "$CERT_DIR/ca.pem" \
  -days 3650 -nodes -subj "/CN=EVtivity OCPP CA" 2>/dev/null

# Server cert signed by CA. The extensions file sets the subjectAltName
# (x509 -req does not copy CSR extensions on every OpenSSL or LibreSSL).
cat > "$CERT_DIR/server-ext.cnf" <<EOF
basicConstraints=CA:FALSE
extendedKeyUsage=serverAuth
subjectAltName=$OCPP_SAN
EOF
openssl req -sha256 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -pkeyopt ec_param_enc:named_curve \
  -keyout "$CERT_DIR/tls.key" -out "$CERT_DIR/server.csr" \
  -nodes -subj "/CN=EVtivity OCPP Server" 2>/dev/null
openssl x509 -req -sha256 -in "$CERT_DIR/server.csr" \
  -CA "$CERT_DIR/ca.pem" -CAkey "$CERT_DIR/ca-key.pem" -CAcreateserial \
  -extfile "$CERT_DIR/server-ext.cnf" \
  -out "$CERT_DIR/tls.crt" -days 3650 2>/dev/null

# Client cert for CSS simulator signed by same CA
openssl req -sha256 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -pkeyopt ec_param_enc:named_curve \
  -keyout "$CERT_DIR/client-key.pem" -out "$CERT_DIR/client.csr" \
  -nodes -subj "/CN=css-simulator" 2>/dev/null
openssl x509 -req -sha256 -in "$CERT_DIR/client.csr" \
  -CA "$CERT_DIR/ca.pem" -CAkey "$CERT_DIR/ca-key.pem" -CAcreateserial \
  -out "$CERT_DIR/client.pem" -days 3650 2>/dev/null

# Delete existing secrets if present, then create fresh
kubectl delete secret "$OCPP_TLS_SECRET" --namespace "$NAMESPACE" --ignore-not-found > /dev/null 2>&1
quiet kubectl create secret generic "$OCPP_TLS_SECRET" \
  --namespace "$NAMESPACE" \
  --from-file=tls.crt="$CERT_DIR/tls.crt" \
  --from-file=tls.key="$CERT_DIR/tls.key" \
  --from-file=ca.crt="$CERT_DIR/ca.pem"

kubectl delete secret "$CSS_TLS_SECRET" --namespace "$NAMESPACE" --ignore-not-found > /dev/null 2>&1
quiet kubectl create secret generic "$CSS_TLS_SECRET" \
  --namespace "$NAMESPACE" \
  --from-file=client.pem="$CERT_DIR/client.pem" \
  --from-file=client-key.pem="$CERT_DIR/client-key.pem" \
  --from-file=ca.pem="$CERT_DIR/ca.pem"

echo "OCPP mTLS and CSS client certificates ready."
fi

# --- Credential rotation values ---
# Bitnami Redis rebuilds its ACL file at start from the Secret <release>-redis-acl
# (chart 27 and later) or the ConfigMap <release>-redis-configuration (earlier
# charts). The rotation job writes the new passwords there.
ROTATION_ARGS=()
if [ "$CREDENTIAL_ROTATION" = "true" ]; then
  read_cluster kubectl get secret "${RELEASE}-redis-acl" --namespace "$NAMESPACE" --ignore-not-found -o name
  if [ -n "$FOUND" ]; then
    REDIS_ACL_KIND=Secret
    REDIS_ACL_NAME="${RELEASE}-redis-acl"
  else
    REDIS_ACL_KIND=ConfigMap
    REDIS_ACL_NAME="${RELEASE}-redis-configuration"
  fi
  ROTATION_ARGS=(
    --set credentialRotation.enabled=true
    --set credentialRotation.database.admin.passwordSecret.name="${RELEASE}-postgresql"
    --set credentialRotation.redis.admin.passwordSecret.name="${RELEASE}-redis"
    --set credentialRotation.redis.aclFile.kind="$REDIS_ACL_KIND"
    --set credentialRotation.redis.aclFile.name="$REDIS_ACL_NAME"
  )
fi

# --- Install EVtivity CSMS ---
echo "Installing EVtivity CSMS..."
# The admin user comes from a hook that runs on an install only. After a first install that failed,
# a second run would count as an upgrade and end without an admin user: remove the failed release,
# so this run installs again. The database, the passwords and the keys above stay.
if [ -n "$HISTORY" ] && [ "$INSTALLED" = "false" ]; then
  echo "Removing the first install, which did not finish..."
  quiet helm uninstall "$RELEASE" --namespace "$NAMESPACE" --wait
fi
set_wait_args
(umask 077 && csms_secret_values > "$WORK_DIR/csms-secrets.yaml")
# install_csms <helm options...>: the last options win.
install_csms() {
  helm upgrade --install "$RELEASE" "$CHART_DIR" \
    --namespace "$NAMESPACE" \
    -f "$WORK_DIR/csms-secrets.yaml" \
    "${DOMAIN_ARGS[@]}" \
    ${CSMS_WAIT_ARGS[@]+"${CSMS_WAIT_ARGS[@]}"} \
    --set fullnameOverride="$RELEASE" \
    --set 'image.pullSecrets[0].name=ghcr-secret' \
    --set gatewayAPI.gateway.gatewayClassName="$GATEWAY_CLASS" \
    --set istio.enabled="$ISTIO_ENABLED" \
    --set istio.mesh="$MESH" \
    --set istio.externalTrafficPolicy="$TRAFFIC_POLICY" \
    --set networkPolicy.enabled="$NETWORK_POLICY" \
    --set dependencies.postgresHost="$POSTGRES_HOST" \
    --set dependencies.postgresPort="$POSTGRES_PORT" \
    --set dependencies.redisHost="$REDIS_HOST" \
    --set dependencies.redisPort="$REDIS_PORT" \
    --set redisTls.enabled="$([ -n "$REDIS_TLS_CA_SECRET" ] && echo true || echo false)" \
    --set redisTls.caSecret="$REDIS_TLS_CA_SECRET" \
    --set ocpp.tls.enabled=true \
    --set ocpp.tls.certSecret="$OCPP_TLS_SECRET" \
    --set ocpp.tls.clientCa="$OCPP_CLIENT_CA" \
    --set css.enabled=true \
    --set css.tls.enabled="$CSS_TLS" \
    --set css.tls.certSecret="$CSS_TLS_SECRET" \
    --set monitoring.enabled="$MONITORING_ENABLED" \
    --set monitoring.loki.enabled="$LOKI_ENABLED" \
    --set monitoring.alloy.enabled="$ALLOY_ENABLED" \
    --set ocpi.enabled=true \
    --set ocpiSim.enabled=true \
    --set ocpiCpoSim.enabled=true \
    ${ROTATION_ARGS[@]+"${ROTATION_ARGS[@]}"} \
    "$@"
}

# Turning the encryption on or off for a running install: pods with and without it would refuse each
# other during the rollout. So the pods first join the mesh, or stay in it, without any rule. Once
# all of them run, the second upgrade adds the rules, or takes the pods out. A state between the two
# goes the same way.
if [ "$INSTALLED" = "true" ]; then
  case "$MESH $MESH_STATE" in
    "none off" | "ambient on") ;;
    *)
      echo "Step 1 of 2: every pod in the mesh, nothing refused yet..."
      install_csms --set istio.enabled=true --set istio.mesh=ambient --set networkPolicy.enabled=false \
        --set istio.peerAuthentication.mode=PERMISSIVE
      wait_for_mesh
      echo "Step 2 of 2..."
      ;;
  esac
fi
install_csms
# Running pods read a new certificate only when they start.
if [ "$INSTALLED" = "true" ] && [ "$KEEP_OCPP_TLS" = "false" ]; then
  kubectl rollout restart "deployment/${RELEASE}-ocpp" "deployment/${RELEASE}-css" --namespace "$NAMESPACE"
fi
# The services read the chart's Secret again, with the same passwords. Kept, the old Secret would be
# taken for current when rotation is turned on again.
if [ "$ROTATION_ON" = "true" ] && [ "$CREDENTIAL_ROTATION" = "false" ]; then
  kubectl delete secret "${RELEASE}-credentials" --namespace "$NAMESPACE" --ignore-not-found > /dev/null
fi
echo "EVtivity CSMS ready."
report_protection "$ENCRYPT_TRAFFIC"
echo "Admin email: admin@evtivity.local"
if [ "$INSTALLED" = "true" ]; then
  echo "Admin password: unchanged"
else
  echo "Admin password: $ADMIN_PASSWORD (must be changed on first login)"
fi
if [ "$MONITORING_ENABLED" = "true" ]; then echo "Grafana admin password: $GRAFANA_ADMIN_PASSWORD"; fi
show_addresses
if [ "$INSTALLED" = "true" ] && [ "$HOSTS_CHANGED" = "true" ]; then moved_list; fi

# Network policies have no effect on a cluster network that does not enforce them, and Kubernetes
# says nothing. So a pod that is not ours tries to reach the CSMS page.
check_network_policies() {
  local pod="${RELEASE}-network-check" address phase=""
  kubectl rollout status "deployment/${RELEASE}-csms" --namespace "$NAMESPACE" --timeout=5m > /dev/null 2>&1 || return 1
  address="$(kubectl get service "${RELEASE}-csms" --namespace "$NAMESPACE" -o 'jsonpath={.spec.clusterIP} {.spec.ports[0].port}')"
  kubectl delete pod "$pod" --namespace "$NAMESPACE" --ignore-not-found > /dev/null 2>&1
  kubectl apply -f - > /dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: $NAMESPACE
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: { runAsNonRoot: true, runAsUser: 1000, seccompProfile: { type: RuntimeDefault } }
  containers:
    - name: check
      image: $CHECK_IMAGE
      command: [sh, -c, "nc -z -w 5 $address"]
      securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: [ALL] } }
EOF
  for _ in $(seq 1 60); do
    phase="$(kubectl get pod "$pod" --namespace "$NAMESPACE" -o 'jsonpath={.status.phase}' 2>/dev/null || true)"
    case "$phase" in Succeeded | Failed) break ;; esac
    sleep 2
  done
  kubectl delete pod "$pod" --namespace "$NAMESPACE" --ignore-not-found --wait=false > /dev/null 2>&1
  case "$phase" in
    Failed) echo "Network policies: enforced, a pod outside the release was refused." ;;
    Succeeded)
      echo "WARNING: the network of this cluster does not enforce network policies: a pod outside the"
      echo "release reached a service. The policies have NO effect until you use a network plugin that"
      echo "enforces them, for example Calico or Cilium."
      ;;
    *) echo "WARNING: could not check whether the cluster enforces network policies." ;;
  esac
}
if [ "$NETWORK_POLICY" = "true" ]; then
  # The init container image of the chart, already on the nodes.
  CHECK_IMAGE="$(grep -oE 'busybox:[0-9.]+@sha256:[0-9a-f]+' "$CHART_DIR/templates/_helpers.tpl")"
  check_network_policies || echo "WARNING: could not check whether the cluster enforces network policies."
fi

echo ""
echo "Run 'kubectl get pods -n $NAMESPACE' to check status."
client_address_note
if [ -n "$WEB_CERT" ]; then check_https; fi
