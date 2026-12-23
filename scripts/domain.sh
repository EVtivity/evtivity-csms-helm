#!/usr/bin/env bash
# The host names and the certificate of the web addresses, for install.sh, which sources this file and
# whose functions and variables it uses. README, "Your Own Domain".
# shellcheck disable=SC2034,SC2154 # shared with install.sh

DEFAULT_DOMAIN="evtivity.local"
SERVICES="csms portal api ocpp ocpi"
DOMAIN_VARIABLES="DOMAIN CSMS_HOST PORTAL_HOST API_HOST OCPP_HOST OCPI_HOST TLS_SECRET TLS_ISSUER TLS_ISSUER_KIND
  OCPP_CERT_SECRET OCPP_HTTP_HOSTS COOKIE_DOMAIN GATEWAY_POD_RANGE"

stop() { # stop <line...>: nothing was changed
  printf 'Error: %s\n' "$1"
  shift
  [ $# -eq 0 ] || printf '%s\n' "$@"
  echo "Nothing was changed."
  exit 1
}
upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }
in_list() { case ",$2," in *",$1,"*) return 0 ;; *) return 1 ;; esac; } # in_list <word> <a,b,c>
# What the operator asked for, before anything fills in a default.
DOMAIN_ASKED=false
for variable in $DOMAIN_VARIABLES; do [ -z "${!variable:-}" ] || DOMAIN_ASKED=true; done
# given <form> <variable...>: catches a typing mistake in what the operator set or typed.
given() {
  local form="$1" pattern is name
  shift
  case "$form" in
    name) pattern='[a-z0-9]([a-z0-9.-]*[a-z0-9])?' is="the name of a Kubernetes object" ;;
    ranges)
      pattern='([0-9]{1,3}(\.[0-9]{1,3}){3}(/(3[0-2]|[12]?[0-9]))?|[0-9A-Fa-f]*:[0-9A-Fa-f:]+(/(12[0-8]|1[01][0-9]|[1-9]?[0-9]))?)'
      pattern="$pattern(,$pattern)*" is="address ranges such as 10.244.0.0/16, separated by commas"
      ;;
  esac
  for name in "$@"; do
    [ -z "${!name:-}" ] || [[ "${!name}" =~ ^($pattern)$ ]] || stop "$name=${!name} must be $is."
  done
}
valid_host() {
  [ "${#1}" -le 253 ] &&
    [[ "$1" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] &&
    ! [[ "$1" =~ \.[0-9]+$ ]]
}
need_host() { # need_host <variable> <value>
  valid_host "$2" || stop "$1=$2 is not a host name. Example: charging.example.com, without https:// and without a path."
}

# --- What the installed release serves ---
# read_domain_state: the only place that reads it, from STORED_VALUES (install.sh). Sets
#   DOMAIN_NOW, NOW_csms ... NOW_ocpi   the domain and the host name of each service
#   CERT_NOW, OCPP_CERT_NOW   the TLS Secrets of the gateway, or nothing
#   PLAIN_NOW     a,b: the hosts where stations connect without TLS
#   COOKIES_NOW, RANGE_NOW, OCPP_RANGE_NOW   api.env.cookieDomain, trustProxy, ocpp.env.trustedProxyCidrs
#   DOMAIN_SET    true when this script set the domain
#   FAILED_GATEWAY   the gatewayAPI values of the newest revision as YAML, when it failed
#   ROUTES_NOW, LISTENERS_NOW   gatewayAPI.routes and gateway.listeners: chart (none written by hand),
#                 short (routes that follow the domain), page (as in the documentation), other
#   OTHER_ROUTES  the hosts of the routes written by hand
fresh_domain_state() {
  local service
  DOMAIN_NOW="$DEFAULT_DOMAIN" CERT_NOW="" OCPP_CERT_NOW="" COOKIES_NOW="" RANGE_NOW="" OCPP_RANGE_NOW=""
  DOMAIN_SET=false FAILED_GATEWAY="" ROUTES_NOW=chart LISTENERS_NOW=chart OTHER_ROUTES=""
  for service in $SERVICES; do printf -v "NOW_$service" '%s' "$service.$DEFAULT_DOMAIN"; done
  PLAIN_NOW="$NOW_ocpp"
}
# chart_routes: the default routes of this chart as compact JSON, without the brackets of the list.
chart_routes() {
  awk '/^gatewayAPI:/ { g = 1 } g && /^  routes:/ { p = 1; next } p && !/^    / { exit } !p { next }
    /- host:/ { printf "%s{\"host\":\"%s\",\"rules\":[", n++ ? "]}," : "", $3; r = 0 }
    /- path:/ { printf "%s{\"path\":\"%s\",", r++ ? "," : "", $3 }
    / service:/ { printf "\"service\":\"%s\"}", $2 }
    END { printf "]}" }' "$CHART_DIR/values.yaml"
}
read_domain_state() {
  local own routes="" listeners="" service host hosts simple listener names plain=true short=true
  fresh_domain_state
  read_cluster helm get values "$RELEASE" --namespace "$NAMESPACE" -o json
  own="$(printf '%s' "$FOUND" | tr -d '\n')"
  case "$own" in *'"ocppHttpHosts":'*) DOMAIN_SET=true ;; esac
  # Helm takes the values of the last good revision, so those of a failed one must be passed again.
  if [ "$DOMAIN_SET" = "true" ] && ! printf '%s\n' "$HISTORY" | tail -n 1 | grep -Eq '[[:space:]]deployed[[:space:]]'; then
    read_cluster helm get values "$RELEASE" --namespace "$NAMESPACE" -o yaml
    FAILED_GATEWAY="$(printf '%s\n' "$FOUND" | awk '/^[^ ]/ { p = /^gatewayAPI:/ } p')"
  fi
  case "$own" in *'"routes":[{'*) routes="${own#*\"routes\":[}" ;; esac
  case "$own" in *'"listeners":[{'*) listeners="${own#*\"listeners\":[}" ;; esac

  DOMAIN_NOW="$(stored_value '"domain":"\([^"]*\)","enabled":[a-z]*,"gateway":{')"
  DOMAIN_NOW="${DOMAIN_NOW:-$DEFAULT_DOMAIN}"
  hosts="$(stored_value '"hosts":{\([^}]*\)},"ocppHttpHosts":')"
  for service in $SERVICES; do
    host="$(printf '%s' "$hosts" | sed -n "s/.*\"$service\":\"\([^\"]*\)\".*/\\1/p")"
    printf -v "NOW_$service" '%s' "${host:-$service.$DOMAIN_NOW}"
    case "$routes" in *"\"host\":\"$service\""*) ;; *) short=false ;; esac
  done
  CERT_NOW="$(stored_value '"tls":{"ocppSecretName":"[^"]*","secretName":"\([^"]*\)"}')"
  OCPP_CERT_NOW="$(stored_value '"tls":{"ocppSecretName":"\([^"]*\)","secretName":')"
  COOKIES_NOW="$(stored_value '"cookieDomain":"\([^"]*\)"')"
  RANGE_NOW="$(stored_value '"trustProxy":"\([^"]*\)"')"
  OCPP_RANGE_NOW="$(stored_value '"trustedProxyCidrs":"\([^"]*\)"')"
  [ "$RANGE_NOW" != "false" ] || RANGE_NOW="" # the API reads it as no proxy

  if [ -n "$routes" ]; then
    if [ "$short" = "true" ]; then
      ROUTES_NOW=short
    else
      ROUTES_NOW=page
      # One route per service, with the path / only, and no sixth one.
      simple='\{"host":"[^"]*","rules":\[\{"path":"/","service":"[a-z]*"\}\]\}'
      printf '%s' "$own" | grep -Eq "\"routes\":\[$simple(,$simple){4}\]" || ROUTES_NOW=other
      for service in $SERVICES; do
        host="$(printf '%s' "$routes" |
          grep -Eo "\"host\":\"[^\"]*\"(,\"parentRefs\":\[[^]]*\])?,\"rules\":\[[^]]*\"service\":\"$service\"" | tail -n 1 | cut -d'"' -f4 || true)"
        if [ -n "$host" ]; then printf -v "NOW_$service" '%s' "$host"; else ROUTES_NOW=other; fi
      done
      DOMAIN_NOW="${NOW_csms#*.}"
    fi
    OTHER_ROUTES="$(printf '%s' "$routes" | grep -Eo '"host":"[^"]*"' | cut -d'"' -f4 | paste -sd' ' -)"
    # A move writes the routes of the chart into the release. They are the operator's once a rule differs.
    case "$routes" in "$(chart_routes)]"*) ROUTES_NOW=chart ;; esac
  fi
  if [ -n "$listeners" ]; then
    LISTENERS_NOW=page
    listener='\{("hostname":"[^"]*",)?"name":"[^"]*","port":(80|443),"protocol":"HTTPS?"(,"tls":\{"certificateRefs":\[\{("kind":"Secret",)?"name":"[^"]*"\}\]\})?\}'
    printf '%s' "$own" | grep -Eq "\"listeners\":\[$listener(,$listener)*\]" || LISTENERS_NOW=other
    # The certificate, when the listeners name one only. Else the operator says which.
    names="$(printf '%s' "$listeners" | grep -Eo '"certificateRefs":\[[^]]*' | grep -Eo '"name":"[^"]*"' | cut -d'"' -f4 | sort -u || true)"
    [ "$(printf '%s\n' "$names" | wc -l)" -gt 1 ] || CERT_NOW="$names"
    case "$listeners" in *'"protocol":"HTTP"'*) ;; *) plain=false ;; esac
  fi

  PLAIN_NOW="$(stored_value '"ocppHttpHosts":\[\([^]]*\)\]' | tr -d '"')"
  hosts=""
  for host in $(printf '%s' "$PLAIN_NOW" | tr ',' ' '); do
    [ "$host" != "ocpp" ] || host="$NOW_ocpp"
    hosts="$hosts${hosts:+,}$host"
  done
  PLAIN_NOW="$hosts"
  if [ -z "$CERT_NOW" ] || [ -n "$listeners" ]; then
    [ "$plain" = "false" ] || in_list "$NOW_ocpp" "$PLAIN_NOW" || PLAIN_NOW="$NOW_ocpp${PLAIN_NOW:+,}$PLAIN_NOW"
  fi
}

# --- What the operator wants ---
private_names() { # the names that no public DNS serves (RFC 6762, RFC 2606, ICANN)
  local service host
  for service in $SERVICES; do
    host="HOST_$service"
    case "${!host}" in *.local | *.test | *.internal) ;; *) return 1 ;; esac
  done
}
certificate_help() { # certificate_help <reason>
  stop "$1" \
    "Give the gateway a certificate in one of two ways, then run this script again:" \
    "  1) a TLS Secret of your own:" \
    "       kubectl create namespace $NAMESPACE" \
    "       kubectl create secret tls ${RELEASE}-web-tls --namespace $NAMESPACE --cert=fullchain.pem --key=privkey.pem" \
    "       DOMAIN=$DOMAIN TLS_SECRET=${RELEASE}-web-tls bash $0" \
    "  2) cert-manager with an issuer of yours:" \
    "       DOMAIN=$DOMAIN TLS_ISSUER=<name of the ClusterIssuer> bash $0" \
    "It must name: $HOST_csms, $HOST_portal, $HOST_api, $HOST_ocpp, $HOST_ocpi"
}
ask_certificate() {
  local choice answer
  echo ""
  echo "$DOMAIN needs a certificate, so that passwords and sessions travel encrypted:"
  echo "  1) a TLS Secret that you created in the namespace $NAMESPACE"
  echo "  2) cert-manager, with an issuer that you set up"
  read -r -p "Choice [1]: " choice
  case "${choice:-1}" in
    1)
      read -r -p "Name of the Secret [${RELEASE}-web-tls]: " answer
      TLS_SECRET="${answer:-${RELEASE}-web-tls}"
      given name TLS_SECRET
      ;;
    2)
      read -r -p "Name of the issuer: " TLS_ISSUER
      [ -n "$TLS_ISSUER" ] || certificate_help "no issuer was named."
      read -r -p "Kind of the issuer, ClusterIssuer or Issuer [ClusterIssuer]: " answer
      TLS_ISSUER_KIND="${answer:-ClusterIssuer}"
      given name TLS_ISSUER
      ;;
    *) stop "invalid choice: $choice" ;;
  esac
}

# certificate_names <file>: the DNS names of a certificate. LibreSSL of macOS has neither -ext nor -checkhost.
certificate_names() { openssl x509 -in "$1" -noout -text 2>/dev/null | grep -Eo 'DNS:[^, ]+' | cut -c5- | tr '[:upper:]' '[:lower:]'; }
# names_host <file> <host>: prints exact or wildcard, nothing when the certificate does not name it.
names_host() {
  local names
  names="$(certificate_names "$1" || true)"
  if printf '%s\n' "$names" | grep -qxF "$2"; then echo exact; elif printf '%s\n' "$names" | grep -qxF "*.${2#*.}"; then echo wildcard; fi
}
# check_certificate <secret> <host...>: stops unless the gateway can present it for these hosts.
check_certificate() {
  local secret="$1" file="$WORK_DIR/web" host missing=""
  shift
  read_secret SECRET_WEB "$secret"
  [ -n "$SECRET_WEB" ] || certificate_help "the TLS Secret $secret does not exist in the namespace $NAMESPACE."
  (umask 077 && secret_value SECRET_WEB 'tls\.crt' > "$file.crt" && secret_value SECRET_WEB 'tls\.key' > "$file.key")
  openssl x509 -in "$file.crt" -noout 2>/dev/null || certificate_help "the TLS Secret $secret holds no certificate in tls.crt."
  [ "$(openssl x509 -in "$file.crt" -noout -pubkey 2>/dev/null)" = "$(openssl pkey -in "$file.key" -pubout 2>/dev/null)" ] ||
    certificate_help "tls.crt and tls.key of the TLS Secret $secret do not belong together."
  openssl x509 -in "$file.crt" -noout -checkend 86400 > /dev/null 2>&1 ||
    certificate_help "the certificate in $secret has expired or expires within a day: $(openssl x509 -in "$file.crt" -noout -enddate | cut -d= -f2)."
  for host in "$@"; do
    [ -n "$(names_host "$file.crt" "$host")" ] || missing="$missing${missing:+, }$host"
  done
  [ -z "$missing" ] || certificate_help "the certificate in $secret does not name $missing."
  if in_list "$HOST_ocpp" "$(printf '%s,' "$@")" && [ "$(names_host "$file.crt" "$HOST_ocpp")" = "wildcard" ]; then
    echo "WARNING: the certificate names $HOST_ocpp only by a wildcard, which charging stations reject by default."
    echo "For stations on wss://$HOST_ocpp create a certificate that names it exactly and set OCPP_CERT_SECRET."
  fi
}

# in_range <IPv4 address> <a,b: ranges>
number_of() {
  local IFS=. part value=0
  for part in $1; do value=$((value * 256 + 10#$part)); done
  echo "$value"
}
in_range() {
  local range bits
  for range in $(printf '%s' "$2" | tr ',' ' '); do
    case "$range" in *:* | "") continue ;; */*) bits="${range#*/}" ;; *) bits=32 ;; esac
    [ $(($(number_of "$1") >> (32 - bits))) -ne $(($(number_of "${range%/*}") >> (32 - bits))) ] || return 0
  done
  return 1
}
need_range() { # need_range <a,b: ranges>: never one that holds a large part of the internet
  local range bits least
  [ -n "$1" ] || stop "the address range of the pods is unknown. Set GATEWAY_POD_RANGE, for example 10.244.0.0/16."
  for range in $(printf '%s' "$1" | tr ',' ' '); do
    least=8 bits="${range#*/}"
    case "$range" in *:*) least=16 ;; esac
    case "$range" in
      ::*) ;;
      */*) [ "$bits" -lt "$least" ] || continue ;;
      *) continue ;;
    esac
    stop "the address range $range is too wide. Everyone in it could forge the address of a client." \
      "Set GATEWAY_POD_RANGE to the range of the pods, for example 10.244.0.0/16."
  done
}
# A pod gets another address with every start, so the API and the OCPP server trust the range.
GATEWAY_PODS=""
read_gateway_pods() {
  read_cluster kubectl get pods --namespace "$NAMESPACE" -l "gateway.networking.k8s.io/gateway-name=$RELEASE" -o 'jsonpath={.items[*].status.podIP}'
  GATEWAY_PODS="$FOUND"
  read_cluster kubectl get pods --namespace envoy-gateway-system \
    -l "gateway.envoyproxy.io/owning-gateway-name=$RELEASE,gateway.envoyproxy.io/owning-gateway-namespace=$NAMESPACE" -o 'jsonpath={.items[*].status.podIP}'
  GATEWAY_PODS="$GATEWAY_PODS $FOUND"
  GATEWAY_PODS="${GATEWAY_PODS# }"
  GATEWAY_PODS="${GATEWAY_PODS% }"
}
holds_pods() { # holds_pods <range> <addresses>: every one of them, and at least one
  local pod
  [ -n "$1" ] && [ -n "$2" ] || return 1
  for pod in $2; do case "$pod" in *:*) return 1 ;; esac; in_range "$pod" "$1" || return 1; done
}
find_pod_range() {
  local pods candidate
  given ranges GATEWAY_POD_RANGE
  if [ -n "${GATEWAY_POD_RANGE:-}" ]; then need_range "$GATEWAY_POD_RANGE"; POD_RANGE="$GATEWAY_POD_RANGE"; return; fi
  POD_RANGE="$RANGE_NOW"
  [ -n "$WEB_CERT" ] || return 0
  read_gateway_pods
  pods="$GATEWAY_PODS"
  if [ -z "$pods" ]; then
    read_cluster kubectl get pods --namespace kube-system -l k8s-app=kube-dns -o 'jsonpath={.items[*].status.podIP}'
    pods="$FOUND"
  fi
  # Without an IPv4 address to compare nothing speaks against the range in use: check_https tells.
  case "$pods" in "" | *:*) [ -z "$RANGE_NOW" ] || return 0 ;; esac
  read_cluster kubectl get configmap kubeadm-config --namespace kube-system --ignore-not-found -o 'jsonpath={.data.ClusterConfiguration}'
  candidate="$(printf '%s\n' "$FOUND" | sed -n 's/^ *podSubnet: *"\{0,1\}\([^"]*\)"\{0,1\} *$/\1/p')"
  if [ -z "$candidate" ]; then
    read_cluster kubectl get nodes -o 'jsonpath={.items[0].status.nodeInfo.kubeletVersion}'
    case "$FOUND" in *"+k3s"*) candidate=10.42.0.0/16 ;; esac
  fi
  for POD_RANGE in "$RANGE_NOW" "$candidate"; do
    if holds_pods "$POD_RANGE" "$pods"; then
      need_range "$POD_RANGE"
      if [ -n "$RANGE_NOW" ] && [ "$POD_RANGE" != "$RANGE_NOW" ]; then
        echo "The gateway has another address range than before: $POD_RANGE instead of $RANGE_NOW. This run corrects it."
      fi
      return
    fi
  done
  POD_RANGE=""
  echo "The address range of the pods of this cluster is needed: the API and the OCPP server believe the"
  echo "gateway only when they know it. A running pod has the address ${pods:-(unknown)}."
  read -r -p "Address range of the pods, for example 10.244.0.0/16: " POD_RANGE || true
  given ranges POD_RANGE
  need_range "$POD_RANGE"
}

# resolve_domain <true: ask questions>: for a run that sets the domain. Changes nothing in the cluster. Sets
#   HOST_csms ... HOST_ocpi, WEB_CERT (the Secret, or nothing: HTTP), OCPP_CERT, PLAIN_HOSTS, COOKIES,
#   POD_RANGE, HOSTS_CHANGED, OLD_OCPP, CERT_PENDING
resolve_domain() {
  local ask="$1" service var now host all="" shared
  local web_hosts=()
  given name TLS_SECRET TLS_ISSUER OCPP_CERT_SECRET
  CERT_PENDING=false HOSTS_CHANGED=false OLD_OCPP="$NOW_ocpp" COOKIES_BEFORE="$COOKIES_NOW"
  if [ -z "${DOMAIN:-}" ]; then
    DOMAIN="$DOMAIN_NOW"
    if [ "$ask" = "true" ]; then
      read -r -p "Domain of the web addresses [$DOMAIN_NOW]: " DOMAIN
      DOMAIN="${DOMAIN:-$DOMAIN_NOW}"
    fi
  fi
  DOMAIN="$(printf '%s' "$DOMAIN" | tr '[:upper:]' '[:lower:]')"
  need_host DOMAIN "$DOMAIN"
  for service in $SERVICES; do
    var="$(upper "$service")_HOST" now="NOW_$service"
    if [ -n "${!var:-}" ]; then
      host="$(printf '%s' "${!var}" | tr '[:upper:]' '[:lower:]')"
    elif [ "$DOMAIN" = "$DOMAIN_NOW" ]; then
      host="${!now}"
    else
      host="$service.$DOMAIN"
    fi
    need_host "$var" "$host"
    if in_list "$host" "$all"; then stop "two addresses have the name $host. Each needs its own."; fi
    all="$all${all:+,}$host"
    printf -v "HOST_$service" '%s' "$host"
    [ "$host" = "${!now}" ] || HOSTS_CHANGED=true
  done

  # An install that serves HTTPS keeps it: browsers refuse HTTP there for a year.
  [ -z "${TLS_SECRET:-}" ] || [ -z "${TLS_ISSUER:-}" ] || stop "set TLS_SECRET or TLS_ISSUER, not both."
  WEB_CERT=""
  if [ -z "${TLS_SECRET:-}${TLS_ISSUER:-}" ]; then
    if [ -n "$CERT_NOW" ]; then
      WEB_CERT="$CERT_NOW"
    elif [ "$HTTPS_ON" = "true" ]; then
      certificate_help "the installed release serves HTTPS and never goes back to HTTP, but its certificate is not known."
    elif private_names || [ "${ALLOW_INSECURE_HTTP:-false}" = "true" ]; then
      :
    elif [ "$ask" = "true" ]; then
      ask_certificate
    else
      certificate_help "$DOMAIN needs a certificate, so that passwords and sessions travel encrypted."
    fi
  fi
  if [ -n "${TLS_ISSUER:-}" ]; then
    TLS_ISSUER_KIND="${TLS_ISSUER_KIND:-ClusterIssuer}"
    case "$TLS_ISSUER_KIND" in ClusterIssuer | Issuer) ;; *) stop "TLS_ISSUER_KIND=$TLS_ISSUER_KIND is not valid. Use ClusterIssuer or Issuer." ;; esac
    read_cluster kubectl get crd certificates.cert-manager.io --ignore-not-found -o name
    [ -n "$FOUND" ] || certificate_help "cert-manager is not installed in this cluster (https://cert-manager.io/docs/installation/)."
    read_cluster kubectl get "$(printf '%s' "$TLS_ISSUER_KIND" | tr '[:upper:]' '[:lower:]').cert-manager.io" "$TLS_ISSUER" --namespace "$NAMESPACE" --ignore-not-found -o name
    [ -n "$FOUND" ] || certificate_help "cert-manager has no $TLS_ISSUER_KIND with the name $TLS_ISSUER."
    # Other host names get another Secret, so the one in use stays until the new one is there.
    WEB_CERT="${RELEASE}-web-tls-$(printf '%s' "$all" | cksum | cut -d' ' -f1)"
  elif [ -n "${TLS_SECRET:-}" ]; then
    WEB_CERT="$TLS_SECRET"
  fi
  OCPP_CERT="${OCPP_CERT_SECRET:-$OCPP_CERT_NOW}"
  [ "$OCPP_CERT" != "none" ] || OCPP_CERT=""
  [ -z "$OCPP_CERT" ] || [ -n "$WEB_CERT" ] || stop "OCPP_CERT_SECRET needs a certificate for the other addresses too (TLS_SECRET or TLS_ISSUER)."

  if [ -z "${TLS_ISSUER:-}" ] && [ -n "$WEB_CERT" ] && [ "$WEB_CERT" = "$CERT_NOW" ] && [ "$HOSTS_CHANGED" = "false" ]; then read_pending; fi
  if [ -n "$WEB_CERT" ]; then
    web_hosts=("$HOST_csms" "$HOST_portal" "$HOST_api" "$HOST_ocpi")
    if [ -n "$OCPP_CERT" ]; then check_certificate "$OCPP_CERT" "$HOST_ocpp"; else web_hosts+=("$HOST_ocpp"); fi
    [ -n "${TLS_ISSUER:-}" ] || [ "$CERT_PENDING" = "true" ] || check_certificate "$WEB_CERT" "${web_hosts[@]}"
  fi

  # Stations cannot follow a redirect safely, so their host answers without TLS too, unless turned off.
  # The old name stays: a station keeps its address until someone changes it there.
  PLAIN_HOSTS="$PLAIN_NOW"
  if in_list "$NOW_ocpp" "$PLAIN_NOW" && ! in_list "$HOST_ocpp" "$PLAIN_NOW"; then
    PLAIN_HOSTS="$HOST_ocpp"
    [ "$INSTALLED" = "false" ] || PLAIN_HOSTS="$HOST_ocpp,$PLAIN_NOW"
  fi
  case "${OCPP_HTTP_HOSTS:-}" in
    "") ;;
    none)
      [ -n "$WEB_CERT" ] || stop "OCPP_HTTP_HOSTS=none needs a certificate: over HTTP stations have no other way than ws://."
      PLAIN_HOSTS=""
      ;;
    *) PLAIN_HOSTS="$(printf '%s' "$OCPP_HTTP_HOSTS" | tr '[:upper:]' '[:lower:]' | tr -d ' ')" ;;
  esac
  for host in $(printf '%s' "$PLAIN_HOSTS" | tr ',' ' '); do
    need_host OCPP_HTTP_HOSTS "$host"
    for service in csms portal api ocpi; do
      var="HOST_$service"
      [ "$host" != "${!var}" ] || stop "OCPP_HTTP_HOSTS names $host, which is not an address for stations."
    done
  done

  # Cookies stay on one host. An install with shared ones keeps them while they reach its hosts: both
  # kinds in one browser would hide each other and end the sessions.
  COOKIES=""
  if [ "$INSTALLED" = "true" ] && [ -n "$COOKIES_NOW" ]; then
    COOKIES="$COOKIES_NOW"
    for service in csms portal api; do
      var="HOST_$service"
      case "${!var}" in "${COOKIES_NOW#.}" | *".${COOKIES_NOW#.}") ;; *) COOKIES="" ;; esac
    done
  fi
  COOKIES="${COOKIE_DOMAIN:-$COOKIES}"
  if [ -n "$COOKIES" ]; then
    shared="${COOKIES#.}"
    need_host COOKIE_DOMAIN "$shared"
    for service in csms portal api; do
      var="HOST_$service"
      case "${!var}" in "$shared" | *".$shared") ;; *) stop "COOKIE_DOMAIN=$COOKIES does not contain ${!var}. Unset it: each page then keeps its own cookies." ;; esac
    done
    case "$shared" in
      *.*.* | "$DEFAULT_DOMAIN") ;;
      *) echo "WARNING: every web address under $shared receives the sign-in cookies, also those of other systems." ;;
    esac
  fi

  if [ "$INSTALLED" = "true" ] && [ -n "$WEB_CERT" ]; then
    case "$(stored_value '"imgSrc":"\([^"]*\)"')" in
      *http://*) echo "WARNING: storage.imgSrc holds an http:// address. Browsers block its images on pages with HTTPS." ;;
    esac
  fi
  find_pod_range
}
# read_pending: cert-manager has not issued the certificate of the installed release yet.
read_pending() {
  read_cluster kubectl get secret "$WEB_CERT" --namespace "$NAMESPACE" --ignore-not-found -o name
  [ -z "$FOUND" ] || return 0
  read_cluster kubectl get certificates.cert-manager.io "$WEB_CERT" --namespace "$NAMESPACE" --ignore-not-found -o name
  [ -z "$FOUND" ] || CERT_PENDING=true
}
# keep_domain: for an upgrade without a request about the domain. Nothing about it changes, but a
# trusted range that no longer holds the gateway is corrected.
# HAND_WRITTEN: true when the listeners are not the ones that this script sets up and tests.
HAND_WRITTEN=false
keep_domain() {
  local service now
  CERT_PENDING=false HOSTS_CHANGED=false OLD_OCPP="$NOW_ocpp" DOMAIN="$DOMAIN_NOW"
  WEB_CERT="$CERT_NOW" OCPP_CERT="$OCPP_CERT_NOW" PLAIN_HOSTS="$PLAIN_NOW" COOKIES="$COOKIES_NOW" POD_RANGE="$RANGE_NOW"
  for service in $SERVICES; do now="NOW_$service"; printf -v "HOST_$service" '%s' "${!now}"; done
  if [ "$DOMAIN_SET" = "false" ] || [ "$LISTENERS_NOW" != "chart" ]; then HAND_WRITTEN=true; return; fi
  [ -z "$WEB_CERT" ] || read_pending
  find_pod_range
}
# ocpp_range: the range that the OCPP server trusts. A value of the operator stays while it holds the gateway.
ocpp_range() {
  if [ -n "${GATEWAY_POD_RANGE:-}" ]; then
    printf '%s' "$GATEWAY_POD_RANGE"
  elif [ -z "$WEB_CERT" ] || holds_pods "$OCPP_RANGE_NOW" "$GATEWAY_PODS"; then
    printf '%s' "$OCPP_RANGE_NOW"
  elif [ -n "$OCPP_RANGE_NOW" ] && { [ -z "$GATEWAY_PODS" ] || [[ "$GATEWAY_PODS" == *:* ]]; }; then
    printf '%s' "$OCPP_RANGE_NOW" # nothing to compare it with
  else
    printf '%s' "$POD_RANGE"
  fi
}
# domain_values: the only place that decides which values about the domain a run passes to Helm, and
# writes them. Sets DOMAIN_ARGS.
#   asked for, or a full run    all of them
#   the newest revision failed  the gateway values it had
#   otherwise                   only a trusted range that changed
domain_values() {
  local ocpp all=false
  DOMAIN_ARGS=()
  if [ "$DOMAIN_ASKED" = "true" ] || [ "${KEEP_SETTINGS:-}" != "true" ]; then all=true; fi
  if [ -n "$FAILED_GATEWAY" ] && [ "${KEEP_SETTINGS:-}" = "true" ]; then
    printf '%s\n' "$FAILED_GATEWAY" > "$WORK_DIR/failed.yaml"
    DOMAIN_ARGS+=(-f "$WORK_DIR/failed.yaml")
  fi
  ocpp="$OCPP_RANGE_NOW"
  if [ "$all" = "true" ] || [ "$HAND_WRITTEN" = "false" ]; then ocpp="$(ocpp_range)"; fi
  {
    if [ "$all" = "true" ] || [ -n "$FAILED_GATEWAY" ] || [ "$POD_RANGE" != "$RANGE_NOW" ]; then
      printf 'api:\n  env:\n    cookieDomain: "%s"\n    trustProxy: "%s"\n' "$COOKIES" "$POD_RANGE"
    fi
    if [ "$all" = "true" ] || [ -n "$FAILED_GATEWAY" ] || [ "$ocpp" != "$OCPP_RANGE_NOW" ]; then
      printf 'ocpp:\n  env:\n    trustedProxyCidrs: "%s"\n' "$ocpp"
    fi
    [ "$all" = "false" ] || gateway_values
  } > "$WORK_DIR/domain.yaml"
  [ ! -s "$WORK_DIR/domain.yaml" ] || DOMAIN_ARGS+=(-f "$WORK_DIR/domain.yaml")
}
gateway_values() {
  local service var host plain=""
  for host in $(printf '%s' "$PLAIN_HOSTS" | tr ',' ' '); do
    # Over HTTP the route of the OCPP host itself answers.
    [ -z "$WEB_CERT" ] && [ "$host" = "$HOST_ocpp" ] || plain="$plain${plain:+, }\"$host\""
  done
  printf 'gatewayAPI:\n  domain: "%s"\n  hosts:\n' "$DOMAIN"
  for service in $SERVICES; do
    var="HOST_$service"
    printf '    %s: "%s"\n' "$service" "$([ "${!var}" = "$service.$DOMAIN" ] || echo "${!var}")"
  done
  printf '  tls:\n    secretName: "%s"\n    ocppSecretName: "%s"\n  ocppHttpHosts: [%s]\n' "$WEB_CERT" "$OCPP_CERT" "$plain"
  # The lists of the documentation page give way to those the chart makes from the domain. A full
  # run resets them anyway.
  if [ "${KEEP_SETTINGS:-}" = "true" ]; then
    [ "$LISTENERS_NOW" = "chart" ] || printf '  gateway:\n    listeners: []\n'
    [ "$ROUTES_NOW" != "page" ] || awk '/^gatewayAPI:/ { g = 1 } g && /^  routes:/ { p = 1; print; next } p && /^    / { print; next } p { exit }' "$CHART_DIR/values.yaml"
  fi
}
# refuse_other_lists <routes that may stay>: stops when this run would lose a route or listener.
refuse_other_lists() {
  case "$ROUTES_NOW" in chart | page) ;; "$1") ;; *) lose_lists ;; esac
  [ "$LISTENERS_NOW" != "other" ] || lose_lists
}
lose_lists() {
  stop "gatewayAPI.routes or gatewayAPI.gateway.listeners of the installed release hold entries of your own:" \
    "  ${OTHER_ROUTES:-listeners}" \
    "This run would lose them. To move them to a domain, write csms, portal, api, ocpp and ocpi as the hosts of the" \
    "five routes, keep your own routes beside them and remove the listeners (README, \"Your Own Domain\"). Then run" \
    "this script again and keep all settings."
}

# --- Changes ---
# request_certificate: asks cert-manager and waits. Sets CERT_PENDING.
request_certificate() {
  local service var
  echo "Requesting the certificate from cert-manager ($TLS_ISSUER)..."
  {
    printf 'apiVersion: cert-manager.io/v1\nkind: Certificate\nmetadata:\n  name: %s\n  namespace: %s\n' "$WEB_CERT" "$NAMESPACE"
    printf '  labels: { app.kubernetes.io/instance: %s, app.kubernetes.io/component: web-certificate }\n' "$RELEASE"
    printf 'spec:\n  secretName: %s\n  secretTemplate:\n' "$WEB_CERT"
    printf '    labels: { app.kubernetes.io/instance: %s, app.kubernetes.io/component: web-certificate }\n' "$RELEASE"
    # OCPP 1.6 stations check the common name, which holds at most 64 characters.
    [ "${#HOST_ocpp}" -gt 64 ] || printf '  commonName: "%s"\n' "$HOST_ocpp"
    printf '  dnsNames:\n'
    for service in ocpp csms portal api ocpi; do var="HOST_$service"; printf '    - "%s"\n' "${!var}"; done
    printf '  usages: [digital signature, key encipherment, server auth]\n'
    printf '  issuerRef: { name: "%s", kind: %s }\n' "$TLS_ISSUER" "$TLS_ISSUER_KIND"
  } | kubectl apply -f - > /dev/null
  CERT_PENDING=true
  if kubectl wait --for=condition=Ready "certificate.cert-manager.io/$WEB_CERT" --namespace "$NAMESPACE" --timeout=3m > /dev/null 2>&1; then
    CERT_PENDING=false
    echo "Certificate ready."
  fi
}
# A running install changes only once the certificate is there.
certificate_for_running_install() {
  [ -n "${TLS_ISSUER:-}" ] || return 0
  request_certificate
  if [ "$CERT_PENDING" = "true" ]; then
    echo "Error: cert-manager has not issued the certificate within 3 minutes:"
    certificate_reason
    echo "The installed release was not changed. Run this script again once the certificate is ready."
    exit 1
  fi
  if [ -n "$OCPP_CERT" ]; then
    check_certificate "$WEB_CERT" "$HOST_csms" "$HOST_portal" "$HOST_api" "$HOST_ocpi"
  else
    check_certificate "$WEB_CERT" "$HOST_csms" "$HOST_portal" "$HOST_api" "$HOST_ocpi" "$HOST_ocpp"
  fi
}
certificate_reason() {
  kubectl get certificates.cert-manager.io "$WEB_CERT" --namespace "$NAMESPACE" -o 'jsonpath={.status.conditions[*].message}' 2>/dev/null || true
  echo ""
  echo "  kubectl describe certificate,certificaterequest,challenge --namespace $NAMESPACE"
}

# --- After the install ---
# check_https: what the gateway answers, through a port-forward: needs neither DNS nor a public address.
CHECK_PID=""
forward_gateway() {
  local namespace="$NAMESPACE" service ports=(:80 :443)
  # Without its certificate the gateway may not open port 443 at all.
  [ "$CERT_PENDING" = "false" ] || ports=(:80)
  service="$(kubectl get service --namespace "$NAMESPACE" -l "gateway.networking.k8s.io/gateway-name=$RELEASE" -o 'jsonpath={.items[0].metadata.name}' 2>/dev/null || true)"
  if [ -z "$service" ]; then
    namespace=envoy-gateway-system
    service="$(kubectl get service --namespace "$namespace" \
      -l "gateway.envoyproxy.io/owning-gateway-name=$RELEASE,gateway.envoyproxy.io/owning-gateway-namespace=$NAMESPACE" -o 'jsonpath={.items[0].metadata.name}' 2>/dev/null || true)"
  fi
  [ -n "$service" ] || return 1
  end_forward
  kubectl port-forward --namespace "$namespace" "service/$service" "${ports[@]}" > "$WORK_DIR/forward.log" 2>&1 &
  CHECK_PID=$!
  disown # else the shell reports it as terminated
  for _ in $(seq 1 20); do
    HTTP_PORT="$(sed -nE 's/^Forwarding from 127\.0\.0\.1:([0-9]+) -> .*/\1/p' "$WORK_DIR/forward.log" | sed -n 1p)"
    HTTPS_PORT="$(sed -nE 's/^Forwarding from 127\.0\.0\.1:([0-9]+) -> .*/\1/p' "$WORK_DIR/forward.log" | sed -n 2p)"
    if [ -n "$HTTP_PORT" ] && { [ -n "$HTTPS_PORT" ] || [ "$CERT_PENDING" = "true" ]; }; then return 0; fi
    kill -0 "$CHECK_PID" 2>/dev/null || return 1
    sleep 1
  done
  return 1
}
end_forward() { [ -z "$CHECK_PID" ] || kill "$CHECK_PID" 2>/dev/null || true; CHECK_PID=""; }
plain_answer() { # plain_answer <host>: status and address of a redirect
  curl -sS -m 10 -o /dev/null -w '%{http_code} %{redirect_url}' -H "Host: $1" --resolve "$1:$HTTP_PORT:127.0.0.1" "http://$1:$HTTP_PORT/" 2>/dev/null || true
}
# warn_missing_chain <secret>: without the intermediate certificates many browsers and stations refuse it.
warn_missing_chain() {
  local file="$WORK_DIR/chain.crt" issuer
  kubectl get secret "$1" --namespace "$NAMESPACE" -o 'jsonpath={.data.tls\.crt}' 2>/dev/null | base64 --decode > "$file" 2>/dev/null || return 0
  [ "$(grep -c 'BEGIN CERTIFICATE' "$file")" = "1" ] || return 0
  issuer="$(openssl x509 -in "$file" -noout -issuer | sed 's/^issuer= *//')"
  [ "$issuer" != "$(openssl x509 -in "$file" -noout -subject | sed 's/^subject= *//')" ] || return 0
  echo "WARNING: the Secret $1 holds only one certificate, issued by $issuer."
  echo "Unless that is a root CA which browsers and stations trust, tls.crt must hold the intermediate certificates too"
  echo "(often called fullchain.pem)."
}
fingerprint() { openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2; }
# presented_problem <host> <secret or nothing>: what is wrong with the certificate that the gateway presents.
presented_problem() {
  local file="$WORK_DIR/presented.crt" stored
  openssl s_client -connect "127.0.0.1:$HTTPS_PORT" -servername "$1" < /dev/null 2>/dev/null | openssl x509 > "$file" 2>/dev/null || true
  if [ -n "$2" ]; then
    stored="$(kubectl get secret "$2" --namespace "$NAMESPACE" -o 'jsonpath={.data.tls\.crt}' 2>/dev/null | base64 --decode 2>/dev/null | fingerprint || true)"
    [ -n "$stored" ] || { echo "the TLS Secret $2 is missing or holds no certificate"; return; }
    [ "$(fingerprint < "$file")" = "$stored" ] || { echo "the gateway does not present the certificate of the Secret $2 for $1"; return; }
  fi
  [ -s "$file" ] || { echo "the gateway presents no certificate for $1"; return; }
  openssl x509 -in "$file" -noout -checkend 0 > /dev/null 2>&1 ||
    { echo "the certificate for $1 has expired: $(openssl x509 -in "$file" -noout -enddate | cut -d= -f2)"; return; }
  [ -n "$(names_host "$file" "$1")" ] || echo "the certificate that the gateway presents does not name $1"
}
# https_problem: prints why HTTPS does not work as it should, or nothing.
https_problem() {
  local answer host api="$HOST_csms"
  [ "$HAND_WRITTEN" = "false" ] || api="$HOST_api"
  forward_gateway || { echo "the gateway has no Service with the ports 443 and 80 yet"; return; }
  if [ "$HAND_WRITTEN" = "false" ]; then
    for host in "$HOST_csms" "$HOST_portal" "$HOST_api"; do
      answer="$(plain_answer "$host")"
      case "$answer" in "301 https://$host"*) ;; *) echo "http://$host does not redirect to HTTPS (answer: ${answer:-none})"; return ;; esac
    done
    answer="$(plain_answer "$HOST_ocpp")"
    case "$(in_list "$HOST_ocpp" "$PLAIN_HOSTS" && echo plain) $answer" in
      "plain 301"* | "plain 000"* | "plain ") echo "stations cannot connect to ws://$HOST_ocpp (answer: ${answer:-none})"; return ;;
      " 301"* | "plain "*) ;;
      *) echo "ws://$HOST_ocpp answers although it is turned off (answer: $answer)"; return ;;
    esac
  fi
  [ "$CERT_PENDING" = "false" ] || return 0
  answer="$(presented_problem "$HOST_csms" "$WEB_CERT")"
  [ -n "$answer" ] || answer="$(presented_problem "$HOST_ocpp" "${OCPP_CERT:-$WEB_CERT}")"
  [ -z "$answer" ] || { echo "$answer"; return; }
  # A made up session: the API ends it, and its answer says whether it believes the gateway.
  answer="$(curl -sS -k -m 10 -i -X POST --resolve "$api:$HTTPS_PORT:127.0.0.1" -H "Host: $api" -H 'cookie: csms_refresh=none' \
    "https://$api:$HTTPS_PORT/v1/auth/refresh" 2>/dev/null | tr -d '\r' || true)"
  if ! printf '%s\n' "$answer" | grep -iq '^set-cookie: csms_refresh='; then
    echo "https://$api/v1 does not reach the API (answer: $(printf '%s\n' "$answer" | head -n 1))"
  elif ! printf '%s\n' "$answer" | grep -iq '^set-cookie: csms_refresh=.*; secure'; then
    echo "SECURE"
  fi
}
check_https() {
  local problem="" tries=36
  command -v curl > /dev/null || { echo "WARNING: HTTPS was not tested: curl is not installed on this machine."; return 0; }
  echo "Checking HTTPS..."
  kubectl rollout status "deployment/${RELEASE}-api" --namespace "$NAMESPACE" --timeout=10m > /dev/null 2>&1 || true
  if [ "$HAND_WRITTEN" = "true" ]; then tries=6; fi
  while :; do
    # In this shell, so that the port-forward can be ended.
    https_problem > "$WORK_DIR/problem"
    problem="$(cat "$WORK_DIR/problem")"
    tries=$((tries - 1))
    # The rollout is over, so what is wrong in the values now stays wrong.
    case "$problem" in SECURE | *"has expired"*) [ "$tries" -le 5 ] || tries=5 ;; esac
    if [ -z "$problem" ] || [ "$tries" -le 0 ]; then break; fi
    sleep 5
  done
  end_forward
  if [ "$problem" = "SECURE" ]; then
    read_gateway_pods
    problem="the API does not trust the gateway: its pods have the address ${GATEWAY_PODS:-(unknown)}, the trusted range is $POD_RANGE.
Sign-in cookies get no Secure flag, and stations on wss:// are refused. Run this script again with GATEWAY_POD_RANGE=<range of the pods>"
  fi
  if [ -z "$problem" ]; then
    if [ "$CERT_PENDING" = "true" ]; then
      echo "HTTPS does not work yet: cert-manager has not issued the certificate. Port 80 only redirects to HTTPS."
      certificate_reason
      echo "An issuer that checks the domain over HTTP needs the DNS records first. Then run this script again: it checks."
    else
      echo "HTTPS works: the gateway presents the certificate, and the API trusts the gateway."
      [ -z "$WEB_CERT" ] || warn_missing_chain "$WEB_CERT"
      [ -z "$OCPP_CERT" ] || warn_missing_chain "$OCPP_CERT"
    fi
  elif [ "$HAND_WRITTEN" = "true" ]; then
    echo "WARNING: $problem. The routes or listeners were written by hand, so this script does not change them."
  else
    echo "Error: the release is installed, but HTTPS does not work as it should: $problem."
    exit 1
  fi
}

# client_address_note: with this policy a node hides the client, and the API believes what the client says.
client_address_note() {
  local policy
  policy="$(kubectl get service --namespace "$NAMESPACE" -l "gateway.networking.k8s.io/gateway-name=$RELEASE" -o 'jsonpath={.items[0].spec.externalTrafficPolicy}' 2>/dev/null || true)"
  [ "$policy" = "Cluster" ] && [ -n "$POD_RANGE" ] || return 0
  echo "WARNING: the load balancer of the gateway hides the address of the clients (externalTrafficPolicy: Cluster)."
  echo "Limits per address and the addresses in the audit log are not reliable, and a client can invent its address."
  echo "To keep the real address:"
  echo "  helm upgrade $RELEASE $CHART_DIR --namespace $NAMESPACE --reset-then-reuse-values --set istio.externalTrafficPolicy=Local"
  echo "This script does not do it by itself: connections then reach only nodes with a gateway pod. A load balancer"
  echo "finds these nodes. Clients that connect to a fixed node address or NodePort may lose the connection."
}
dns_record() { # dns_record <name> <address> [note]
  local type=A
  [ -n "$2" ] || return 0
  case "$2" in *:*) type=AAAA ;; *[a-zA-Z]*) type=CNAME ;; esac
  printf '  %-40s %-5s %s%s\n' "$1" "$type" "$2" "${3:-}"
}
# show_addresses: the DNS records to enter, and how stations connect.
show_addresses() {
  local scheme=http service var address="" tls_address host
  [ -z "$WEB_CERT" ] || scheme=https
  echo ""
  echo "Dashboard: $scheme://$HOST_csms"
  echo "Portal:    $scheme://$HOST_portal"
  if [ -n "$WEB_CERT" ]; then
    echo "Stations:  wss://$HOST_ocpp/<stationId> (recommended)"
    for host in $(printf '%s' "$PLAIN_HOSTS" | tr ',' ' '); do echo "           ws://$host/<stationId> (no TLS)"; done
    if [ -n "$PLAIN_HOSTS" ]; then
      echo "The password of a station on ws:// travels readable. Use wss:// where a station can. When no station needs"
      echo "ws:// any more, turn it off: KEEP_SETTINGS=true OCPP_HTTP_HOSTS=none bash $0"
    fi
  fi
  [ "$DOMAIN" != "$DEFAULT_DOMAIN" ] || return 0
  for _ in $(seq 1 12); do
    address="$(kubectl get gateways.gateway.networking.k8s.io "$RELEASE" --namespace "$NAMESPACE" -o 'jsonpath={.status.addresses[0].value}' 2>/dev/null || true)"
    # Istio names its own Service while there is no address.
    case "$address" in *.svc.cluster.local) address="" ;; esac
    [ -z "$address" ] || break
    sleep 5
  done
  tls_address="$(kubectl get service "${RELEASE}-ocpp-tls" --namespace "$NAMESPACE" -o 'jsonpath={.status.loadBalancer.ingress[0].ip}{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
  echo ""
  if [ -n "$address" ]; then
    echo "DNS records:"
    for service in $SERVICES; do var="HOST_$service"; dns_record "${!var}" "$address"; done
  else
    echo "The gateway has no address yet. Once it has one, point $HOST_csms, $HOST_portal, $HOST_api,"
    echo "$HOST_ocpp and $HOST_ocpi to it:"
    echo "  kubectl get gateway $RELEASE --namespace $NAMESPACE"
    echo "  kubectl get service ${RELEASE}-ocpp-tls --namespace $NAMESPACE   (port 8443, for client certificates)"
  fi
  if kubectl get secret "$OCPP_TLS_SECRET" --namespace "$NAMESPACE" -o 'jsonpath={.data.tls\.crt}' 2>/dev/null | base64 --decode > "$WORK_DIR/ocpp-tls.crt" 2>/dev/null &&
    [ -n "$(names_host "$WORK_DIR/ocpp-tls.crt" "ocpp-tls.$DOMAIN")" ]; then
    dns_record "ocpp-tls.$DOMAIN" "$tls_address" "   (port 8443)"
  else
    echo "Port 8443 has its own address (${tls_address:-none yet}) and keeps its certificate. Stations reach it by a name in it:"
    echo "  $(certificate_names "$WORK_DIR/ocpp-tls.crt" 2>/dev/null | paste -sd' ' - || true)"
  fi
}
moved_list() {
  local signs="Everyone signs in again. "
  # Shared cookies reach the new hosts too.
  [ -z "$COOKIES" ] || [ "$COOKIES" != "$COOKIES_BEFORE" ] || signs=""
  echo ""
  echo "The host names changed. ${signs}Change by hand what holds an old address:"
  echo "  - in the CSMS: the Company Portal URL, printed QR codes, host lists of reCAPTCHA and Google Maps"
  echo "  - webhooks at Stripe and Adyen, and the allowed origins at Adyen"
  echo "  - the sign-in address (ACS URL) at the identity provider of SSO"
  echo "  - passkeys: they belong to the old address, so users register new ones"
  echo "  - the CORS rule of the storage bucket, the server address in the mobile app"
  echo "  - OCPI partners (new versions address https://$HOST_ocpi/ocpi/versions) and bus depot systems"
  echo "  - stations: ws://$OLD_OCPP $(in_list "$OLD_OCPP" "$PLAIN_HOSTS" && echo "still works until you turn it off" || echo "does not work any more")"
}
