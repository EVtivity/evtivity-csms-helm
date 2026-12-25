{{/*
Expand the name of the chart.
*/}}
{{- define "evtivity-csms.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
*/}}
{{- define "evtivity-csms.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "evtivity-csms.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "evtivity-csms.labels" -}}
helm.sh/chart: {{ include "evtivity-csms.chart" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: evtivity-csms
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
{{- end }}

{{/*
Component labels (call with dict "context" $ "component" "api")
*/}}
{{- define "evtivity-csms.componentLabels" -}}
{{ include "evtivity-csms.labels" .context }}
app.kubernetes.io/name: {{ include "evtivity-csms.name" .context }}-{{ .component }}
app.kubernetes.io/instance: {{ .context.Release.Name }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/*
Component selector labels
*/}}
{{- define "evtivity-csms.componentSelectorLabels" -}}
app.kubernetes.io/name: {{ include "evtivity-csms.name" .context }}-{{ .component }}
app.kubernetes.io/instance: {{ .context.Release.Name }}
{{- end }}

{{/*
Pod labels: the selector labels plus the component and the application, for kubectl -l and the
service label of the logs. Never in a selector, which cannot change on an upgrade.
*/}}
{{- define "evtivity-csms.podLabels" -}}
{{ include "evtivity-csms.componentSelectorLabels" . }}
app.kubernetes.io/component: {{ .component }}
app.kubernetes.io/part-of: evtivity-csms
{{- include "evtivity-csms.meshPodLabel" .context }}
{{- end }}

{{/*
"ambient" while the Istio ambient mesh encrypts the traffic between the services, else empty
(istio.mesh; missing after helm upgrade --reuse-values from an older chart).
*/}}
{{- define "evtivity-csms.mesh" -}}
{{- $istio := .Values.istio | default dict -}}
{{- $mesh := toString (dig "mesh" "none" $istio) -}}
{{- if not (has $mesh (list "none" "ambient")) -}}
{{- fail (printf "istio.mesh %q is not supported. Use none or ambient." $mesh) -}}
{{- end -}}
{{- if eq $mesh "ambient" -}}
{{- if not $istio.enabled -}}
{{- fail "istio.mesh=ambient needs istio.enabled=true: the encryption between the services works only with Istio as the gateway." -}}
{{- end -}}
{{- if not (has (include "evtivity-csms.meshMode" .) (list "STRICT" "PERMISSIVE")) -}}
{{- fail (printf "istio.peerAuthentication.mode %q is not supported with istio.mesh=ambient. Use STRICT, or PERMISSIVE while you turn the encryption on or off." (include "evtivity-csms.meshMode" .)) -}}
{{- end -}}
ambient
{{- end -}}
{{- end }}

{{/*
"true" when Istio injects sidecars into the namespace of the release, by a label the operator set
(istio-injection=enabled or istio.io/rev). Empty where the chart cannot read the cluster (helm
template, Argo CD).
*/}}
{{- define "evtivity-csms.injectsSidecars" -}}
{{- $namespace := lookup "v1" "Namespace" "" .Release.Namespace | default dict -}}
{{- $labels := dig "metadata" "labels" dict $namespace | default dict -}}
{{- if or (eq (get $labels "istio-injection" | toString) "enabled") (and (hasKey $labels "istio.io/rev") (ne (get $labels "istio-injection" | toString) "disabled")) -}}
true
{{- end -}}
{{- end }}

{{/*
"true" while the rules of releases up to 0.1.56 must stay (templates/istio/earlier-rules.yaml): the
operator put the pods into a mesh without this chart, so these rules work. By a label of the
namespace (sidecars, or istio.io/dataplane-mode=ambient), by a sidecar annotation in the pod
annotations of the values, or by istio.keepEarlierRules, for helm template and Argo CD, which cannot
read the namespace.
*/}}
{{- define "evtivity-csms.keepsEarlierRules" -}}
{{- $keep := dig "keepEarlierRules" false (.Values.istio | default dict) -}}
{{- if and .Values.istio.enabled (not (include "evtivity-csms.mesh" .)) -}}
{{- $namespace := lookup "v1" "Namespace" "" .Release.Namespace | default dict -}}
{{- $labels := dig "metadata" "labels" dict $namespace | default dict -}}
{{- $annotated := false -}}
{{- range list "api" "ocpp" "ocpi" "worker" "css" "csms" "portal" "ocpiSim" "ocpiCpoSim" -}}
{{- if eq (get ((index $.Values .).podAnnotations | default dict) "sidecar.istio.io/inject" | toString) "true" }}{{ $annotated = true }}{{ end -}}
{{- end -}}
{{- if or $keep $annotated (include "evtivity-csms.injectsSidecars" .) (eq (get $labels "istio.io/dataplane-mode" | toString) "ambient") -}}
true
{{- end -}}
{{- end -}}
{{- end }}

{{/*
What the cluster holds, for the switch guard and the install notes, as YAML: podsOutside, the running
pods of this release that are not in the ambient mesh, and databasesOutside, the bundled PostgreSQL
and Redis pods in use that are not. Empty where the chart cannot read the cluster.
*/}}
{{- define "evtivity-csms.meshState" -}}
{{- $on := include "evtivity-csms.activeComponents" . | fromYaml -}}
{{- $podsOutside := list -}}
{{- $databasesOutside := list -}}
{{- range $pod := (lookup "v1" "Pod" .Release.Namespace "").items -}}
{{- $labels := .metadata.labels | default dict -}}
{{- $instance := get $labels "app.kubernetes.io/instance" -}}
{{- if and (eq (dig "status" "phase" "" $pod) "Running") (ne (get $labels "istio.io/dataplane-mode") "ambient") -}}
{{- if and (eq $instance $.Release.Name) (eq (get $labels "app.kubernetes.io/part-of") "evtivity-csms") -}}
{{- $podsOutside = append $podsOutside .metadata.name -}}
{{- end -}}
{{- range $name := list "postgresql" "redis" -}}
{{- if and (get $on $name) (eq $instance (printf "%s-%s" $.Release.Name $name)) (eq (get $labels "app.kubernetes.io/name") $name) -}}
{{- $databasesOutside = append $databasesOutside $pod.metadata.name -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- toYaml (dict "podsOutside" $podsOutside "databasesOutside" $databasesOutside) -}}
{{- end }}

{{/*
STRICT: only encrypted connections, and only the callers of evtivity-csms.connections. PERMISSIVE:
the pods join the mesh, but nothing is refused yet, so old pods still reach new ones.
*/}}
{{- define "evtivity-csms.meshMode" -}}
{{- dig "peerAuthentication" "mode" "STRICT" (.Values.istio | default dict) -}}
{{- end }}

{{/*
The label that puts a pod into the ambient mesh, on its own line, or nothing. Never in a selector.
*/}}
{{- define "evtivity-csms.meshPodLabel" -}}
{{- if include "evtivity-csms.mesh" . }}
istio.io/dataplane-mode: ambient
{{- end }}
{{- end }}

{{/*
Pod labels of a job: the selector labels plus the mesh label.
*/}}
{{- define "evtivity-csms.jobPodLabels" -}}
{{ include "evtivity-csms.componentSelectorLabels" . }}
{{- include "evtivity-csms.meshPodLabel" .context }}
{{- end }}

{{/*
The service account of a pod that has none of its own: the rules of the mesh name a caller by it.
Nothing without the mesh, so an existing install keeps the account its pods run as.
Usage: {{- include "evtivity-csms.serviceAccountName" (dict "context" . "component" "api") | nindent 6 }}
*/}}
{{- define "evtivity-csms.serviceAccountName" -}}
{{- if include "evtivity-csms.mesh" .context -}}
serviceAccountName: {{ include "evtivity-csms.fullname" .context }}-{{ .component }}
{{- end -}}
{{- end }}

{{/*
Secret name
*/}}
{{- define "evtivity-csms.secretName" -}}
{{- if .Values.secrets.existingSecret }}
{{- .Values.secrets.existingSecret }}
{{- else }}
{{- include "evtivity-csms.fullname" . }}-secrets
{{- end }}
{{- end }}

{{/*
Name of the credentials Secret that the rotation job owns (credentialRotation).
Helm never renders it, so an upgrade cannot put back a rotated-away password.
*/}}
{{- define "evtivity-csms.credentialsSecretName" -}}
{{- include "evtivity-csms.fullname" . }}-credentials
{{- end }}

{{/*
Effective credentialRotation values as YAML. helm upgrade --reuse-values keeps
the values of the installed chart, and charts before 0.1.43 have no
credentialRotation block, so every key is read with dig and the default from
values.yaml. Keep these defaults in step with values.yaml.
Usage: {{- $r := include "evtivity-csms.credentialRotation" . | fromYaml }}
*/}}
{{- define "evtivity-csms.credentialRotation" -}}
{{- $v := .Values.credentialRotation | default dict -}}
{{- $r := dict
  "enabled" (dig "enabled" false $v)
  "schedule" (dig "schedule" "0 3 1 * *" $v)
  "timeZone" (dig "timeZone" "" $v)
  "suspend" (dig "suspend" false $v)
  "rolloutTimeoutSeconds" (dig "rolloutTimeoutSeconds" 900 $v)
  "revokeDelaySeconds" (dig "revokeDelaySeconds" 120 $v)
  "database" (dict
    "enabled" (dig "database" "enabled" true $v)
    "appUser" (dig "database" "appUser" "evtivity_app" $v)
    "groupRole" (dig "database" "groupRole" "evtivity_app_group" $v)
    "rotateOwner" (dig "database" "rotateOwner" true $v)
    "admin" (dict
      "user" (dig "database" "admin" "user" "postgres" $v)
      "passwordSecret" (dict
        "name" (dig "database" "admin" "passwordSecret" "name" "" $v)
        "key" (dig "database" "admin" "passwordSecret" "key" "postgres-password" $v))))
  "redis" (dict
    "enabled" (dig "redis" "enabled" true $v)
    "admin" (dict
      "user" (dig "redis" "admin" "user" "default" $v)
      "passwordSecret" (dict
        "name" (dig "redis" "admin" "passwordSecret" "name" "" $v)
        "key" (dig "redis" "admin" "passwordSecret" "key" "redis-password" $v)))
    "aclFile" (dict
      "kind" (dig "redis" "aclFile" "kind" "Secret" $v)
      "name" (dig "redis" "aclFile" "name" "" $v)
      "key" (dig "redis" "aclFile" "key" "users.acl" $v)))
  "resources" (dig "resources" (dict
    "requests" (dict "cpu" "50m" "memory" "128Mi")
    "limits" (dict "cpu" "500m" "memory" "256Mi")) $v)
  "nodeSelector" (dig "nodeSelector" dict $v)
  "tolerations" (dig "tolerations" list $v)
  "affinity" (dig "affinity" dict $v)
-}}
{{- toYaml $r -}}
{{- end }}

{{/*
Services that connect to PostgreSQL and Redis, as a comma-separated list of the
enabled ones (api, ocpp, ocpi, worker, css).
*/}}
{{- define "evtivity-csms.credentialComponents" -}}
{{- $enabled := list }}
{{- range $component := list "api" "ocpp" "ocpi" "worker" "css" }}
{{- if (index $.Values $component).enabled }}
{{- $enabled = append $enabled $component }}
{{- end }}
{{- end }}
{{- join "," $enabled }}
{{- end }}

{{/*
Secret environment of one service, key by key (secretKeyRef, never envFrom): a pod
gets only the keys it uses, so a compromised pod cannot read another service's
Redis password, sign tokens or decrypt settings it never needs (SH-M21).
DATABASE_URL, and REDIS_URL from the service's own key (REDIS_URL_API,
REDIS_URL_OCPP, REDIS_URL_OCPI, REDIS_URL_WORKER, REDIS_URL_CSS): each service
connects to Redis as its own ACL user (redis/acl-rules.conf). With
credentialRotation.enabled both come from the credentials Secret instead of the
chart Secret. "keys" lists the other chart Secret keys the service reads
(JWT_SECRET, SETTINGS_ENCRYPTION_KEY). With redisTls.enabled it also sets
REDIS_TLS_CA_PEM, the CA that signed the Redis server certificate, which the
services trust for rediss://.
Usage: include "evtivity-csms.credentialsEnv" (dict "context" . "component" "api" "keys" (list "JWT_SECRET"))
*/}}
{{- define "evtivity-csms.credentialsEnv" -}}
{{- $chartSecret := include "evtivity-csms.secretName" .context -}}
{{- $secret := $chartSecret -}}
{{- if (.context.Values.credentialRotation | default dict).enabled -}}
{{- $secret = include "evtivity-csms.credentialsSecretName" .context -}}
{{- end -}}
- name: DATABASE_URL
  valueFrom:
    secretKeyRef:
      name: {{ $secret }}
      key: DATABASE_URL
- name: REDIS_URL
  valueFrom:
    secretKeyRef:
      name: {{ $secret }}
      key: REDIS_URL_{{ upper .component }}
{{- range $key := (.keys | default list) }}
- name: {{ $key }}
  valueFrom:
    secretKeyRef:
      name: {{ $chartSecret }}
      key: {{ $key }}
{{- end }}
{{- if .context.Values.redisTls.enabled }}
- name: REDIS_TLS_CA_PEM
  valueFrom:
    secretKeyRef:
      name: {{ required "redisTls.caSecret is required when redisTls.enabled is true" .context.Values.redisTls.caSecret }}
      key: {{ .context.Values.redisTls.caKey }}
{{- end }}
{{- end }}

{{/*
DATABASE_URL of the migrate and seed jobs: the database owner. With
credentialRotation.enabled it is MIGRATE_DATABASE_URL of the credentials Secret.
*/}}
{{- define "evtivity-csms.ownerDatabaseUrlEnv" -}}
- name: DATABASE_URL
  valueFrom:
    secretKeyRef:
      {{- if (.Values.credentialRotation | default dict).enabled }}
      name: {{ include "evtivity-csms.credentialsSecretName" . }}
      key: MIGRATE_DATABASE_URL
      {{- else }}
      name: {{ include "evtivity-csms.secretName" . }}
      key: DATABASE_URL
      {{- end }}
{{- end }}

{{/*
ConfigMap name
*/}}
{{- define "evtivity-csms.configMapName" -}}
{{- include "evtivity-csms.fullname" . }}-config
{{- end }}

{{/*
Image for a component.
Usage: {{ include "evtivity-csms.image" (dict "context" $ "component" "api" "values" .Values.api) }}
*/}}
{{- define "evtivity-csms.image" -}}
{{- $registry := .context.Values.image.registry -}}
{{- $tag := default (default .context.Chart.AppVersion .context.Values.image.tag) .values.image.tag -}}
{{- $repository := .values.image.repository -}}
{{- if $repository -}}
{{- printf "%s:%s" $repository $tag -}}
{{- else -}}
{{- printf "%s/%s:%s" $registry .component $tag -}}
{{- end -}}
{{- end }}

{{/*
Image pull policy
*/}}
{{- define "evtivity-csms.imagePullPolicy" -}}
{{- .Values.image.pullPolicy | default "IfNotPresent" }}
{{- end }}

{{/*
App settings sensitive Secret name
*/}}
{{- define "evtivity-csms.appSettingsSensitiveSecretName" -}}
{{- if .Values.appSettings.sensitive.existingSecret }}
{{- .Values.appSettings.sensitive.existingSecret }}
{{- else }}
{{- include "evtivity-csms.fullname" . }}-app-settings-sensitive
{{- end }}
{{- end }}

{{/*
"true" when a proxy list entry is an IPv6 CIDR of prefix 96 or less that starts
with a zero group (::/80, ::ffff:0.0.0.0/96, 0:0::/64): such a range holds the
IPv4-mapped addresses, and the proxy check compares an IPv4 peer in that form,
so it trusts every IPv4 peer (security review R2-L2). Real proxy ranges never
start with a zero group. Empty otherwise.
*/}}
{{- define "evtivity-csms.trustsEveryIpv4" -}}
{{- if regexMatch "^(?i)(::|0{1,4}:)[0-9a-f:.]*/[0-9]+$" . -}}
{{- if le (atoi (regexFind "[0-9]+$" .)) 96 }}true{{ end -}}
{{- end -}}
{{- end }}

{{/*
The init container image, pinned by digest (the busybox 1.37 index, the same
pin as the CSMS CI build context check).
*/}}
{{- define "evtivity-csms.initImage" -}}
busybox:1.37@sha256:bdf57e528e45e4433820e045b29b4597825a1c9e38353532d90a01445013f82e
{{- end }}

{{/*
The command that waits for PostgreSQL or Redis: until the port accepts a connection. In the ambient
mesh ztunnel accepts it at once, also while the server is down, so there the bundled servers must
answer: PostgreSQL to an SSLRequest, Redis to PING, Redis with TLS to a broken handshake (an alert).
Usage: command: {{ include "evtivity-csms.waitCommand" (dict "context" . "name" "postgres") }}
*/}}
{{- define "evtivity-csms.waitCommand" -}}
{{- $d := .context.Values.dependencies -}}
{{- $address := printf "%v %v" (get $d (printf "%sHost" .name)) (get $d (printf "%sPort" .name)) -}}
{{- $ready := printf "nc -z %s" $address -}}
{{- $component := ternary "postgresql" "redis" (eq .name "postgres") -}}
{{- if and (include "evtivity-csms.mesh" .context) (get (include "evtivity-csms.activeComponents" .context | fromYaml) $component) -}}
{{- $hello := `PING\r\n` -}}
{{- if eq .name "postgres" -}}
{{- $hello = `\000\000\000\010\004\322\026\057` -}}
{{- else if .context.Values.redisTls.enabled -}}
{{- $hello = `\026\003\001\000\005\001\000\000\001\377` -}}
{{- end -}}
{{- $ready = printf "printf '%s' | nc -w 3 %s 2> /dev/null | grep -q ." $hello $address -}}
{{- end -}}
{{- list "sh" "-c" (printf "until %s; do echo \"waiting for %s...\"; sleep 2; done" $ready .name) | toJson -}}
{{- end }}

{{/*
Init containers that wait for PostgreSQL and Redis to be ready.
Uses dependencies.postgresHost/redisHost from values.yaml.
*/}}
{{- define "evtivity-csms.waitForDeps" -}}
- name: wait-for-postgres
  image: {{ include "evtivity-csms.initImage" . }}
  securityContext:
    {{- include "evtivity-csms.containerSecurityContext" . | nindent 4 }}
  command: {{ include "evtivity-csms.waitCommand" (dict "context" . "name" "postgres") }}
- name: wait-for-redis
  image: {{ include "evtivity-csms.initImage" . }}
  securityContext:
    {{- include "evtivity-csms.containerSecurityContext" . | nindent 4 }}
  command: {{ include "evtivity-csms.waitCommand" (dict "context" . "name" "redis") }}
{{- end }}

{{/*
Security headers of the CSMS and portal pages (SH-M20), the same as the images'
packages/<app>/nginx-security-headers.conf: change both together. Included in
every location of the nginx ConfigMaps, because nginx drops server-level
add_header in a location that sets its own. frame-ancestors works only as a
header. Referrer-Policy keeps the origin: Google Maps keys restricted by referrer
need it. Browsers apply HSTS only on responses that reached them over HTTPS.
The img-src also lists the object storage origins of storage.imgSrc (the
images' STORAGE_IMG_SRC), after https://*.amazonaws.com.
Usage: include "evtivity-csms.nginxSecurityHeaders" (dict "app" "csms" "context" $) (app "portal" for the portal)
*/}}
{{- define "evtivity-csms.nginxSecurityHeaders" -}}
{{- $app := .app -}}
{{- $storageOrigins := include "evtivity-csms.storageImgSrc" .context -}}
{{- $csp :="default-src 'self'; script-src 'self' https://www.google.com/recaptcha/ https://www.gstatic.com/recaptcha/ https://www.googletagmanager.com https://maps.googleapis.com https://js.stripe.com https://*.js.stripe.com https://m.stripe.network https://*.adyen.com; style-src 'self' 'unsafe-inline'; font-src 'self'; img-src 'self' data: blob: https://maps.gstatic.com https://maps.googleapis.com https://*.ggpht.com https://*.googleusercontent.com https://*.amazonaws.com https://*.stripe.com https://*.adyen.com; connect-src 'self' http: https:; frame-src 'self' blob: https://www.google.com/recaptcha/ https://www.google.com/maps/ https://js.stripe.com https://*.js.stripe.com https://hooks.stripe.com https://m.stripe.network https:; object-src 'none'; base-uri 'self'; form-action 'self' https:; frame-ancestors 'none'" -}}
{{- if eq $app "portal" -}}
{{- $csp = "default-src 'self'; script-src 'self' https://www.google.com/recaptcha/ https://www.gstatic.com/recaptcha/ https://www.googletagmanager.com https://js.stripe.com https://*.js.stripe.com https://m.stripe.network https://maps.googleapis.com https://*.adyen.com; style-src 'self' 'unsafe-inline'; font-src 'self'; img-src 'self' data: https://*.stripe.com https://maps.gstatic.com https://maps.googleapis.com https://*.ggpht.com https://*.googleusercontent.com https://*.amazonaws.com https://*.adyen.com; connect-src 'self' http: https:; frame-src 'self' https://www.google.com/recaptcha/ https://js.stripe.com https://*.js.stripe.com https://hooks.stripe.com https://m.stripe.network https:; object-src 'none'; base-uri 'self'; form-action 'self' https:; frame-ancestors 'none'" -}}
{{- end -}}
{{- if ne $storageOrigins "" -}}
{{- $csp = replace "https://*.amazonaws.com" (printf "https://*.amazonaws.com %s" $storageOrigins) $csp -}}
{{- end -}}
add_header Content-Security-Policy "{{ $csp }}" always;
add_header X-Frame-Options "DENY" always;
add_header X-Content-Type-Options "nosniff" always;
add_header Referrer-Policy "strict-origin-when-cross-origin" always;
add_header Strict-Transport-Security "max-age=31536000" always;
{{- end }}

{{/*
The location of the frame Google Analytics runs in, for the CSMS and portal
nginx ConfigMaps. The page may frame it, and the sandbox gives it an origin of
its own: Google's script cannot read the page. It reaches Google Analytics only,
never the advertising hosts. The images carry the same location in
packages/{csms,portal}/nginx.conf: change both together.
*/}}
{{- define "evtivity-csms.nginxAnalyticsFrame" -}}
location = /analytics-frame.html {
    add_header Cache-Control "no-store" always;
    add_header Content-Security-Policy "default-src 'none'; script-src 'self' https://www.googletagmanager.com; connect-src https://*.google-analytics.com https://*.analytics.google.com; img-src https://*.google-analytics.com; base-uri 'none'; form-action 'none'; sandbox allow-scripts; frame-ancestors 'self'" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "no-referrer" always;
    add_header Strict-Transport-Security "max-age=31536000" always;
    try_files $uri =404;
}
{{- end }}

{{/*
The object storage origins of storage.imgSrc, space-separated, for the CSP
img-src of the CSMS and portal pages (images stored with an S3-compatible
provider). Each origin is scheme://host[:port] with an optional *. wildcard, the
grammar of the images' docker-security-headers.sh (STORAGE_IMG_SRC): change both
together. Anything else fails the render, so the value cannot change the rest of
the policy. Empty when unset.
*/}}
{{- define "evtivity-csms.storageImgSrc" -}}
{{- $raw := (.Values.storage | default dict).imgSrc -}}
{{- if kindIs "invalid" $raw }}{{ $raw = "" }}{{ end -}}
{{- if not (kindIs "string" $raw) -}}
{{- fail "storage.imgSrc must be a string of space-separated origins, for example \"https://s3.example.com http://minio.local:9000\"." -}}
{{- end -}}
{{- $origins := list -}}
{{- if ne (trim $raw) "" -}}
{{- range $origin := regexSplit "\\s+" (trim $raw) -1 -}}
{{- if not (regexMatch "^https?://(\\*\\.)?[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?$" $origin) -}}
{{- fail (printf "storage.imgSrc: invalid origin %q (expected scheme://host[:port], for example https://s3.example.com)." $origin) -}}
{{- end -}}
{{- $origins = append $origins $origin -}}
{{- end -}}
{{- end -}}
{{- join " " $origins -}}
{{- end }}

{{/*
Install warnings of NOTES.txt about values that leave an install weaker than it
looks: a gateway without HTTPS, and no trusted proxy for the API or OCPP behind
the gateway. Empty when none applies. The chart render checks render it.
*/}}
{{- define "evtivity-csms.deploymentWarnings" -}}
{{- if and .Values.gatewayAPI.enabled .Values.gatewayAPI.gateway.create }}
{{- $gw := include "evtivity-csms.addresses" . | fromYaml }}
{{- if ne $gw.scheme "https" }}

WARNING: the Gateway has no HTTPS listener. Sign-in cookies, passwords and station
Basic Auth credentials travel unencrypted. Set your domain and a certificate
(gatewayAPI.domain, gatewayAPI.tls.secretName) before you use this install outside a
test network.
{{- else if and .Values.ocpp.enabled $gw.plainOcpp }}

WARNING: stations may connect without TLS to ws://{{ join " and ws://" $gw.plainOcpp }}.
The password of such a station travels readable. Use wss:// where a station can, and
turn it off when no station needs it (gatewayAPI.ocppHttpHosts, or the HTTP listener
of your own list).
{{- end }}
{{- end }}

{{- if and .Values.gatewayAPI.enabled (not .Values.api.env.trustProxy) }}

WARNING: api.env.trustProxy is empty. Behind the gateway the API sees every request
as plain HTTP from the gateway address: sign-in cookies get no Secure flag and all
clients share one rate limit. Set it to the gateway pod range. The chart refuses to
render without it once the Gateway has an HTTPS listener.
{{- end }}

{{- if and .Values.ocpp.enabled .Values.gatewayAPI.enabled (not .Values.ocpp.env.trustedProxyCidrs) }}

WARNING: ocpp.env.trustedProxyCidrs is empty. Stations reach the OCPP server through
the gateway, so the per-IP connection limits count every station as the gateway
address. Set it to the gateway pod range.
{{- end }}

{{- end }}

{{/*
Pod security context of every workload (SH-M23, the Pod Security "restricted"
profile): non-root as the image's own user, RuntimeDefault seccomp, and the
volume group of that user. uid: node images 1000, nginx-unprivileged 101,
Grafana 472, Prometheus 65534, Loki 10001, Alloy 473.
Usage: include "evtivity-csms.podSecurityContext" (dict "uid" 1000)
*/}}
{{- define "evtivity-csms.podSecurityContext" -}}
runAsNonRoot: true
runAsUser: {{ .uid }}
runAsGroup: {{ .uid }}
fsGroup: {{ .uid }}
seccompProfile:
  type: RuntimeDefault
{{- end }}

{{/*
Container security context of every container: no privilege escalation, no
capabilities, read-only root filesystem (writable paths are emptyDir volumes,
/tmp in every pod).
*/}}
{{- define "evtivity-csms.containerSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop: ["ALL"]
{{- end }}

{{/*
Pod and container security context of the credential rotation jobs. They run
the migrate image as its unprivileged node user (uid 1000) and write no files.
*/}}
{{- define "evtivity-csms.rotationPodSecurityContext" -}}
runAsNonRoot: true
runAsUser: 1000
runAsGroup: 1000
seccompProfile:
  type: RuntimeDefault
{{- end }}

{{- define "evtivity-csms.rotationContainerSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop: ["ALL"]
{{- end }}

{{/*
The NOTES.txt line about the portal passkey relying party, or empty. It reads the
host of PORTAL_URL as the ConfigMap renders it, the URL the API builds the portal
relying party from. Only while api.env.webauthnRpId is set.
*/}}
{{- define "evtivity-csms.passkeyPortalNote" -}}
{{- $webauthnRpId := .Values.api.env.webauthnRpId | default "" | toString | trim | lower }}
{{- if ne $webauthnRpId "" }}
{{- $config := include (print $.Template.BasePath "/configmap.yaml") . | fromYaml }}
{{- $portalUrl := get ($config.data | default dict) "PORTAL_URL" | default "" | toString }}
{{- $portalHost := "" }}
{{- if $portalUrl }}{{ $portalHost = (urlParse $portalUrl).hostname | lower }}{{ end }}
{{- if and $portalHost (or (contains ":" $portalHost) (regexMatch "(^|\\.)[0-9]+$" $portalHost)) }}
{{- printf "the portal is served from the IP address %s, where browsers refuse passkeys, so drivers cannot use them. Serve the portal on a domain name to offer them." $portalHost }}
{{- else if and $portalHost (ne $portalHost $webauthnRpId) (not (hasSuffix (printf ".%s" $webauthnRpId) $portalHost)) }}
{{- printf "api.env.webauthnRpId %s is not the portal host %s or a parent domain of it, so the portal uses %s as its passkey relying party. Drivers and operators keep separate passkeys." $webauthnRpId $portalHost $portalHost }}
{{- end }}
{{- end }}
{{- end }}


{{/*
The values paths under .value that hold a value: one path per line. An empty
string, null, an empty list and an empty map hold none.
*/}}
{{- define "evtivity-csms.settingLeaves" -}}
{{- $prefix := .prefix -}}
{{- range $key, $value := .value -}}
{{- $path := printf "%s.%s" $prefix $key -}}
{{- if kindIs "map" $value -}}
{{- include "evtivity-csms.settingLeaves" (dict "prefix" $path "value" $value) -}}
{{- else if not (or (kindIs "invalid" $value) (eq (toString $value) "") (and (kindIs "slice" $value) (eq (len $value) 0))) -}}
{{- printf "%s\n" $path -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
The appSettings paths a values file sets that the CSMS Settings own, one per line.
The chart writes only deployment settings: secrets, object storage (s3), the mobile
app (mobile), notifications.webhookAllowedPrivateHosts, the guest rate limits and
system.updateCheckEnabled. Every other value is ignored and refused from v0.2.0.
Names removed in earlier releases fail the render instead and are not listed.
*/}}
{{- define "evtivity-csms.movedSettings" -}}
{{- $deployment := list "appSettings.notifications.webhookAllowedPrivateHosts" "appSettings.guest.startsPerIpPerHour" "appSettings.guest.declinesPerIpPerHour" "appSettings.system.updateCheckEnabled" "appSettings.sensitive.existingSecret" -}}
{{- $movedSensitive := list "twilioAccountSid" "twilioFromNumber" "stripePublishableKey" "recaptchaSiteKey" "pncHubjectBaseUrl" "pncHubjectTokenUrl" "pncHubjectClientId" "marketingGtagPortal" "marketingGtagCsms" "sentryDsn" "ssoCert" -}}
{{- $leaves := include "evtivity-csms.settingLeaves" (dict "prefix" "appSettings" "value" (.Values.appSettings | default dict)) | trim -}}
{{- range $path := splitList "\n" $leaves -}}
{{- $parts := splitList "." $path -}}
{{- $group := "" -}}
{{- if gt (len $parts) 1 }}{{ $group = index $parts 1 }}{{ end -}}
{{- $removed := or (has $group (list "audit" "refreshTokens" "logs")) (hasSuffix "RetentionDays" $path) -}}
{{- $isSecret := and (eq $group "sensitive") (not (has (last $parts) $movedSensitive)) -}}
{{- if and (ne $path "") (not (has $group (list "s3" "mobile"))) (not (has $path $deployment)) (not $removed) (not $isSecret) -}}
{{- printf "%s\n" $path -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Where in the CSMS a moved appSettings path is set, for the install notes.
*/}}
{{- define "evtivity-csms.settingPlace" -}}
{{- /* Settings removed in v0.1.53 (nothing read them): no place, NOTES says they were removed. */ -}}
{{- $removed := list "appSettings.system.name" "appSettings.notifications.emailEnabled" "appSettings.ocpp.commandRetryMaxAttempts" "appSettings.ocpp.commandRetryBaseDelayMs" "appSettings.ocpp.commandRetryMaxDelayMs" -}}
{{- if not (has . $removed) -}}
{{- $parts := splitList "." . -}}
{{- $group := "" -}}
{{- if gt (len $parts) 1 }}{{ $group = index $parts 1 }}{{ end -}}
{{- $name := last $parts -}}
{{- if eq $group "sensitive" -}}
{{- if hasPrefix "marketingGtag" $name -}}Settings > Marketing
{{- else if eq $name "recaptchaSiteKey" -}}Settings > Security > reCAPTCHA
{{- else if eq $name "stripePublishableKey" -}}Settings > Payment > Stripe
{{- else if hasPrefix "twilio" $name -}}Settings > Notification
{{- else if hasPrefix "pncHubject" $name -}}Settings > Integrations & Features > Plug & Charge
{{- else if eq $name "ssoCert" -}}Settings > Security > SSO
{{- else -}}Settings > Integrations & Features
{{- end -}}
{{- else if eq $group "ocpp" -}}Settings > Integrations & Features > OCPP
{{- else if has $group (list "company" "system" "invoice" "pdf") -}}Settings > Company Info
{{- else if has $group (list "security" "sso") -}}Settings > Security
{{- else if has $group (list "payments" "simulated" "adyen" "prepaid" "paymentTerminals" "stripe") -}}Settings > Payment
{{- else if has $group (list "ai" "chatbotAi" "supportAi" "opsAi" "driverAi" "aiInsights" "aiWorkers") -}}Settings > AI
{{- else if has $group (list "smtp" "notifications" "twilio") -}}Settings > Notification
{{- else if eq $group "sustainability" -}}Settings > Sustainability
{{- else if eq $group "smartCharging" -}}Settings > Smart Charging
{{- else -}}Settings > Integrations & Features
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
The port of the worker's Prometheus endpoint (queue depth). worker.env is
missing after helm upgrade --reuse-values from an older chart.
*/}}
{{- define "evtivity-csms.workerMetricsPort" -}}
{{- (.Values.worker.env | default dict).metricsPort | default "9092" | int -}}
{{- end }}

{{/*
The components of this release and whether they run, as YAML. redis-acl-sync and migrate run before
an upgrade applies its rules, so they always count.
*/}}
{{- define "evtivity-csms.activeComponents" -}}
{{- $v := .Values -}}
{{- $monitoring := $v.monitoring.enabled -}}
{{- /* Without a known gateway no rule may name one: an empty caller list would allow everyone. */ -}}
{{- /* gatewayFrom names it for the network policies only, never for the mesh. */ -}}
{{- $gateways := (include "evtivity-csms.gateways" . | fromYaml).gateways -}}
{{- $np := $v.networkPolicy | default dict -}}
{{- $on := dict
  "gateway" (and $v.gatewayAPI.enabled (or $gateways (and $np.enabled $np.gatewayFrom)) | empty | not)
  "api" $v.api.enabled "ocpp" $v.ocpp.enabled "ocpi" $v.ocpi.enabled "worker" $v.worker.enabled
  "css" $v.css.enabled "csms" $v.csms.enabled "portal" $v.portal.enabled
  "ocpi-sim" $v.ocpiSim.enabled "ocpi-cpo-sim" $v.ocpiCpoSim.enabled
  "prometheus" $monitoring "grafana" $monitoring
  "loki" (and $monitoring $v.monitoring.loki.enabled) "alloy" (and $monitoring $v.monitoring.alloy.enabled)
  "postgresql" (eq (include "evtivity-csms.bundled" (dict "context" . "host" $v.dependencies.postgresHost "name" "postgresql")) "true")
  "redis" (eq (include "evtivity-csms.bundled" (dict "context" . "host" $v.dependencies.redisHost "name" "redis-master")) "true")
  "migrate" true "redis-acl-sync" true "seed-settings" true
  "seed-admin" $v.initialAdmin.enabled "seed-demo" $v.seedDemo.enabled
  "credential-rotation" (eq (toString (dig "enabled" false ($v.credentialRotation | default dict))) "true")
-}}
{{- toYaml $on -}}
{{- end }}

{{/*
Which pod may call which, the one source of the AuthorizationPolicies (istio.mesh) and the
NetworkPolicies (networkPolicy.enabled, for Envoy Gateway). YAML: "listeners", one entry per pod
that listens, each with the component and its "ports": the container port and the callers, or
"everyone". A caller is a component, or "gateway". A listener without a port here refuses every caller (health ports: only
the kubelet reads them, which neither kind of rule stops). Disabled components do not appear.
*/}}
{{- define "evtivity-csms.connections" -}}
{{- $v := .Values -}}
{{- $on := include "evtivity-csms.activeComponents" . | fromYaml -}}
{{- /* The OCPP pods read the conformance test responder that a worker run starts. */ -}}
{{- $ocsp := (($v.worker.env | default dict).octtOcspResponderUrl | default "") -}}
{{- $ocspPort := 0 -}}
{{- if $ocsp -}}
{{- $url := urlParse $ocsp -}}
{{- $ocspPort = ternary 443 80 (eq $url.scheme "https") -}}
{{- with regexFind ":[0-9]+$" $url.host -}}{{- $ocspPort = trimPrefix ":" . | int -}}{{- end -}}
{{- end -}}
{{- $services := list "api" "ocpp" "ocpi" "worker" "css" -}}
{{- $all := list
  (dict "component" "api" "ports" (list
    (dict "port" $v.api.port "callers" (list "gateway" "portal" "worker"))
    (dict "port" 9091 "callers" (list "prometheus"))))
  (dict "component" "ocpp" "ports" (list
    (dict "port" $v.ocpp.port "callers" (list "gateway" "css" "worker"))
    (dict "port" $v.ocpp.tls.port "everyone" true "skip" (not $v.ocpp.tls.enabled))))
  (dict "component" "ocpi" "ports" (list
    (dict "port" $v.ocpi.port "callers" (list "gateway" "ocpi-sim" "ocpi-cpo-sim"))))
  (dict "component" "worker" "ports" (list
    (dict "port" (include "evtivity-csms.workerMetricsPort" .) "callers" (list "prometheus"))
    (dict "port" $ocspPort "callers" (list "ocpp") "skip" (eq $ocspPort 0))))
  (dict "component" "css" "ports" list)
  (dict "component" "csms" "ports" (list (dict "port" $v.csms.port "callers" (list "gateway"))))
  (dict "component" "portal" "ports" (list (dict "port" $v.portal.port "callers" (list "gateway"))))
  (dict "component" "ocpi-sim" "ports" (list (dict "port" $v.ocpiSim.port "callers" (list "ocpi"))))
  (dict "component" "ocpi-cpo-sim" "ports" (list (dict "port" $v.ocpiCpoSim.port "callers" (list "ocpi"))))
  (dict "component" "prometheus" "ports" (list (dict "port" 9090 "callers" (list "grafana"))))
  (dict "component" "grafana" "ports" list)
  (dict "component" "loki" "ports" (list (dict "port" 3100 "callers" (list "grafana" "alloy"))))
  (dict "component" "alloy" "ports" list)
  (dict "component" "postgresql" "ports" (list
    (dict "port" 5432 "callers" (concat $services (list "migrate" "seed-settings" "seed-admin" "seed-demo" "credential-rotation")))))
  (dict "component" "redis" "ports" (list
    (dict "port" 6379 "callers" (concat $services (list "redis-acl-sync" "credential-rotation")))))
-}}
{{- $listeners := list -}}
{{- range $all -}}
{{- if get $on .component -}}
{{- $ports := list -}}
{{- range .ports -}}
{{- $callers := list -}}
{{- range (.callers | default list) }}{{ if get $on . }}{{ $callers = append $callers . }}{{ end }}{{ end -}}
{{- if and (not .skip) (or .everyone $callers) -}}
{{- $ports = append $ports (dict "port" (int .port) "everyone" (.everyone | default false) "callers" $callers) -}}
{{- end -}}
{{- end -}}
{{- $listeners = append $listeners (dict "component" .component "ports" $ports) -}}
{{- end -}}
{{- end -}}
{{- toYaml (dict "listeners" $listeners) -}}
{{- end }}

{{/*
"true" when a dependencies host is the Service of the PostgreSQL or Redis that scripts/install.sh
installs beside this release (<release>-postgresql, <release>-redis-master), under any of its names
inside the cluster. A public name that only starts the same is an external server.
*/}}
{{- define "evtivity-csms.bundled" -}}
{{- $service := printf "%s-%s" .context.Release.Name .name -}}
{{- $namespace := .context.Release.Namespace -}}
{{- has (toString .host) (list $service (printf "%s.%s" $service $namespace) (printf "%s.%s.svc" $service $namespace) (printf "%s.%s.svc.cluster.local" $service $namespace)) -}}
{{- end }}

{{/*
Labels that select the pods of a listener: ours, or those of the bundled PostgreSQL and Redis.
*/}}
{{- define "evtivity-csms.listenerSelectorLabels" -}}
{{- if has .component (list "postgresql" "redis") -}}
app.kubernetes.io/name: {{ .component }}
app.kubernetes.io/instance: {{ .context.Release.Name }}-{{ .component }}
{{- else -}}
{{ include "evtivity-csms.componentSelectorLabels" . }}
{{- end -}}
{{- end }}

{{/*
The gateways in front of the services, as YAML "gateways" with name and namespace: the one of this
chart, else those of gatewayAPI.parentRefs, and every one a route names itself.
*/}}
{{- define "evtivity-csms.gateways" -}}
{{- $refs := list -}}
{{- if .Values.gatewayAPI.gateway.create -}}
{{- $refs = append $refs (dict "name" (include "evtivity-csms.fullname" .)) -}}
{{- else -}}
{{- $refs = concat $refs (.Values.gatewayAPI.parentRefs | default list) -}}
{{- end -}}
{{- range (include "evtivity-csms.addresses" . | fromYaml).routes }}{{ $refs = concat $refs (.parentRefs | default list) }}{{ end -}}
{{- $gateways := list -}}
{{- range $refs -}}
{{- $gateways = append $gateways (dict "name" .name "namespace" (.namespace | default $.Release.Namespace)) -}}
{{- end -}}
{{- toYaml (dict "gateways" ($gateways | uniq)) -}}
{{- end }}

{{/*
Every host name and listener of the gateway, as YAML. The only place that reads gatewayAPI.domain,
hosts, tls, ocppHttpHosts, routes and gateway.listeners (test/domain.test.mjs refuses another one):
  scheme     https when a listener serves TLS, else http
  listeners  gatewayAPI.gateway.listeners, or derived: HTTP on 80, and HTTPS on 443 with tls.secretName
  routes     gatewayAPI.routes with full host names, without the rules of services that are off.
             "section" names the listener a route attaches to, "name" its HTTPRoute when the host
             name does not give it, "redirect" the route that sends every request to HTTPS
  hosts      the host of each service: api, csms, portal, ocpp, ocpi. That of the route with
             the short name, else of the last route with the service
  pages      the hosts of csms and portal, one per rule
  apiHosts   where the pages of csms and portal reach the API: their own host when it serves /v1
  plainOcpp  the hosts where stations connect without TLS
Values carried over by --reuse-values lack the newer keys, so each is read with a default.
Usage: {{ $gw := include "evtivity-csms.addresses" . | fromYaml }}
*/}}
{{- define "evtivity-csms.addresses" -}}
{{- $v := .Values.gatewayAPI -}}
{{- $names := list "csms" "portal" "api" "ocpp" "ocpi" -}}
{{- $domain := $v.domain | default "evtivity.local" | toString | lower -}}
{{- $tls := $v.tls | default dict -}}
{{- $secret := $tls.secretName | default "" -}}
{{- $ocppSecret := $tls.ocppSecretName | default "" -}}
{{- $listeners := $v.gateway.listeners | default list -}}
{{- $own := $v.hosts | default dict -}}
{{- range $key, $_ := $own -}}
{{- if not (has $key $names) -}}
{{- fail (printf "gatewayAPI.hosts.%s is not supported. Use csms, portal, api, ocpp or ocpi." $key) -}}
{{- end -}}
{{- end -}}
{{- range $host := concat (list $domain) (values $own) -}}
{{- if and $host (not (regexMatch "^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z0-9]([a-z0-9-]*[a-z0-9])?$" (toString $host))) -}}
{{- fail (printf "gatewayAPI.domain and gatewayAPI.hosts take a host name such as charging.example.com, got %q" (toString $host)) -}}
{{- end -}}
{{- end -}}
{{- if and $ocppSecret (not $secret) -}}
{{- fail "gatewayAPI.tls.ocppSecretName needs gatewayAPI.tls.secretName, the certificate of the other hosts" -}}
{{- end -}}
{{- if and $secret (not $v.gateway.create) -}}
{{- fail "gatewayAPI.tls.secretName needs gatewayAPI.gateway.create: the listeners of your own Gateway decide which certificate it presents" -}}
{{- end -}}
{{- if and $secret $listeners -}}
{{- fail "gatewayAPI.tls.secretName and gatewayAPI.gateway.listeners exclude each other: remove the listeners, and the chart makes them" -}}
{{- end -}}

{{- $full := dict -}}
{{- range $names -}}
{{- $_ := set $full . (get $own . | default (printf "%s.%s" . $domain)) -}}
{{- end -}}

{{- $routes := list -}}
{{- $hosts := dict -}}
{{- $named := dict -}}
{{- $ocppRoutes := list -}}
{{- $v1 := list -}}
{{- $pages := list -}}
{{- range $route := $v.routes -}}
{{- $host := get $full (toString $route.host) | default $route.host -}}
{{- $rules := list -}}
{{- range $route.rules -}}
{{- /* The route with the short name of the service, else the last one with it. */ -}}
{{- if eq (toString $route.host) .service -}}{{- $_ := set $named .service true -}}{{- $_ := set $hosts .service $host -}}{{- end -}}
{{- if not (get $named .service) -}}{{- $_ := set $hosts .service $host -}}{{- end -}}
{{- if and (eq .service "api") (eq (toString .path) "/v1") -}}{{- $v1 = append $v1 $host -}}{{- end -}}
{{- if eq .service "ocpp" -}}{{- $ocppRoutes = append $ocppRoutes $host -}}{{- end -}}
{{- if has .service (list "csms" "portal") -}}{{- $pages = append $pages $host -}}{{- end -}}
{{- $component := get $.Values .service | default dict -}}
{{- if or (not (has .service $names)) $component.enabled -}}{{- $rules = append $rules . -}}{{- end -}}
{{- end -}}
{{- if or $rules (not $route.rules) -}}
{{- $section := "" -}}
{{- if and $secret (not $route.parentRefs) -}}
{{- $section = ternary "https-ocpp" "https" (and (ne $ocppSecret "") (eq $host $full.ocpp)) -}}
{{- end -}}
{{- $routes = append $routes (merge (dict "host" $host "rules" $rules "section" $section) $route) -}}
{{- end -}}
{{- end -}}

{{- $plain := list -}}
{{- range $v.ocppHttpHosts -}}
{{- $plain = append $plain (get $full (toString .) | default .) -}}
{{- end -}}
{{- /* Over HTTP the OCPP route itself answers its host already. */ -}}
{{- $extra := $plain | uniq -}}
{{- if not $secret -}}{{- range $ocppRoutes -}}{{- $extra = without $extra . -}}{{- end -}}{{- end -}}
{{- if and $extra .Values.ocpp.enabled -}}
{{- $routes = append $routes (dict "name" "ocpp-http" "hosts" $extra "rules" (list (dict "path" "/" "service" "ocpp")) "section" (ternary "http" "" (ne $secret ""))) -}}
{{- end -}}
{{- if $secret -}}
{{- $routes = append $routes (dict "name" "https-redirect" "redirect" true "section" "http") -}}
{{- end -}}

{{- if not $listeners -}}
{{- $http := dict "name" "http" "port" 80 "protocol" "HTTP" -}}
{{- /* Without a host name a listener serves every host of the routes. */ -}}
{{- $outside := false -}}
{{- range concat (values $own) $plain -}}
{{- if and . (not (hasSuffix (printf ".%s" $domain) (toString .))) -}}{{- $outside = true -}}{{- end -}}
{{- end -}}
{{- if not (or $secret $outside) -}}{{- $_ := set $http "hostname" (printf "*.%s" $domain) -}}{{- end -}}
{{- $listeners = list $http -}}
{{- if $secret -}}
{{- $listeners = append $listeners (dict "name" "https" "port" 443 "protocol" "HTTPS" "tls" (dict "certificateRefs" (list (dict "name" $secret)))) -}}
{{- end -}}
{{- if $ocppSecret -}}
{{- $listeners = append $listeners (dict "name" "https-ocpp" "hostname" $full.ocpp "port" 443 "protocol" "HTTPS" "tls" (dict "certificateRefs" (list (dict "name" $ocppSecret)))) -}}
{{- end -}}
{{- end -}}
{{- $scheme := "http" -}}
{{- $http := false -}}
{{- range $listeners -}}
{{- if has .protocol (list "HTTPS" "TLS") -}}{{- $scheme = "https" -}}{{- end -}}
{{- if eq (toString .protocol) "HTTP" -}}{{- $http = true -}}{{- end -}}
{{- end -}}
{{- /* Listeners of the user, HTTP included, and a Gateway of their own serve every route. */ -}}
{{- if and (not $secret) (or $http (not $v.gateway.create)) -}}{{- $plain = concat $ocppRoutes $plain -}}{{- end -}}

{{- $apiHosts := dict -}}
{{- range list "csms" "portal" -}}
{{- $page := get $hosts . -}}
{{- $_ := set $apiHosts . (ternary $page (get $hosts "api") (has $page $v1)) -}}
{{- end -}}
{{- dict "scheme" $scheme "listeners" $listeners "routes" $routes "hosts" $hosts "pages" $pages "apiHosts" $apiHosts "plainOcpp" ($plain | uniq) | toYaml -}}
{{- end }}
