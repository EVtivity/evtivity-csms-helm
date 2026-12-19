#!/usr/bin/env bash
# Render tests for the deployment settings: the settings ConfigMap renders only
# deployment settings (storage, the mobile app, the webhook allowed hosts, the guest
# rate limits, the update check) and the Secret only secrets; a values file that
# sets a dashboard setting renders none of it and the install notes list it with
# where to set it in the CSMS; names removed in earlier releases (data retention,
# AI sampling values and per-surface API keys) fail the render; and the deployment
# values keep the API's checks (TC-AI-C-03 for the provider keys).
#
# Usage: scripts/test-app-settings.sh   (from anywhere; needs helm 3 and node)
# Exit: 0 when every check passes, 1 otherwise. Prints one line per failure and
# a summary line.
set -uo pipefail

CHART="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

S=(--set secrets.databaseUrl=postgres://u:p@db:5432/evtivity
  --set secrets.redisUrls.api=redis://api:p@r:6379 --set secrets.redisUrls.ocpp=redis://ocpp:p@r:6379
  --set secrets.redisUrls.ocpi=redis://ocpi:p@r:6379 --set secrets.redisUrls.worker=redis://worker:p@r:6379
  --set secrets.redisUrls.css=redis://css:p@r:6379
  --set secrets.jwtSecret=placeholderplaceholderplaceholder12
  --set secrets.settingsEncryptionKey=placeholderplaceholderplaceholder12
  --set initialAdmin.password=PlaceholderPassw0rd!)

pass=0
fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }

# render <out file> <helm args...>: writes settings.json of the configmap.
render() {
  local out="$1"
  shift
  helm template t "$CHART" "${S[@]}" --show-only templates/app-settings-configmap.yaml "$@" > "$TMP/render.yaml" 2> "$TMP/render.err" || return 1
  node -e '
    const fs = require("fs");
    const doc = fs.readFileSync(process.argv[1], "utf8");
    const body = doc.split("\n  settings.json: |\n")[1].replace(/^    /gm, "");
    fs.writeFileSync(process.argv[2], JSON.stringify(JSON.parse(body)));
  ' "$TMP/render.yaml" "$out"
}

# expect_json <settings file> <expected JSON object>: every key equals.
expect_json() {
  node -e '
    const got = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const want = JSON.parse(process.argv[2]);
    let n = 0;
    for (const [k, v] of Object.entries(want)) {
      if (!(k in got)) { console.log("missing " + k); n++; continue; }
      if (JSON.stringify(got[k]) !== JSON.stringify(v)) {
        console.log(k + ": got " + JSON.stringify(got[k]) + ", want " + JSON.stringify(v)); n++;
      }
    }
    process.exit(n ? 1 : 0);
  ' "$1" "$2"
}

# expect_fail <label> <message part> <helm args...>
expect_fail() {
  local label="$1" msg="$2"
  shift 2
  if render "$TMP/x.json" "$@"; then
    bad "$label: rendered, want a failure"
  elif grep -qF -- "$msg" "$TMP/render.err"; then
    ok
  else
    bad "$label: failed for another reason: $(head -1 "$TMP/render.err")"
  fi
}

# 6. TC-AI-C-03: the removed keys fail the render, the per-provider keys map
# to their encrypted settings in the sensitive settings Secret.
for k in chatbotAiApiKey supportAiApiKey; do
  expect_fail "sensitive.$k" "appSettings.sensitive.$k was removed" --set "appSettings.sensitive.$k=sk-old"
done
for v in chatbotAi.temperature=0.2 chatbotAi.topP=0.9 supportAi.topK=40; do
  expect_fail "$v" "appSettings.${v%%=*} was removed" --set "appSettings.$v"
done
# --reuse-values from an older release with the removed keys nulled renders.
if render "$TMP/nulled.json" --set appSettings.sensitive.chatbotAiApiKey=null \
  --set appSettings.sensitive.supportAiApiKey=null --set appSettings.chatbotAi.temperature=null; then
  ok
else
  bad "removed keys set to null: render failed: $(head -1 "$TMP/render.err")"
fi

# render_secret <out file> <helm args...>: writes sensitive-settings.json of the Secret.
render_secret() {
  local out="$1"
  shift
  helm template t "$CHART" "${S[@]}" --show-only templates/app-settings-secret.yaml "$@" > "$TMP/secret.yaml" 2> "$TMP/render.err" || return 1
  node -e '
    const fs = require("fs");
    const doc = fs.readFileSync(process.argv[1], "utf8");
    const body = doc.split("sensitive-settings.json: |\n")[1];
    fs.writeFileSync(process.argv[2], JSON.stringify(JSON.parse(body.trim())));
  ' "$TMP/secret.yaml" "$out"
}
if render_secret "$TMP/secret.json" --set appSettings.sensitive.aiAnthropicApiKey=sk-ant-test \
  --set appSettings.sensitive.aiOpenaiApiKey=sk-openai-test --set appSettings.sensitive.aiGeminiApiKey=gemini-test \
  --set appSettings.sensitive.aiDeepseekApiKey=sk-deepseek-test; then
  if r=$(expect_json "$TMP/secret.json" '{"ai.anthropic.apiKeyEnc":"sk-ant-test","ai.openai.apiKeyEnc":"sk-openai-test",
"ai.gemini.apiKeyEnc":"gemini-test","ai.deepseek.apiKeyEnc":"sk-deepseek-test"}'); then ok; else bad "provider keys: $r"; fi
  if node -e '
    const got = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    process.exit(Object.keys(got).some((k) => /^(chatbotAi|supportAi)\./.test(k)) ? 1 : 0);
  ' "$TMP/secret.json"; then ok; else bad "provider keys: a per-surface key is rendered"; fi
else
  bad "provider keys: render failed: $(head -1 "$TMP/render.err")"
fi
# No provider key set: the Secret holds no AI key.
if render_secret "$TMP/secret-empty.json"; then
  if node -e '
    const got = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    process.exit(Object.keys(got).some((k) => k.startsWith("ai.")) ? 1 : 0);
  ' "$TMP/secret-empty.json"; then ok; else bad "no provider key: an AI key is rendered"; fi
else
  bad "no provider key: render failed: $(head -1 "$TMP/render.err")"
fi

# PL-M1: the Android attestation service account (a private key) renders into
# the app settings Secret, and no ConfigMap of the chart holds a key ending in Enc
# even with every secret value set. With an existing sensitive Secret it fails.
SA='{"type":"service_account","private_key":"-----BEGIN PRIVATE KEY-----\\nX\\n-----END PRIVATE KEY-----\\n"}'
printf '%s' "$SA" > "$TMP/sa.json"
if render_secret "$TMP/secret-sa.json" --set-file "appSettings.mobile.attestation.androidServiceAccount=$TMP/sa.json"; then
  if node -e '
    const got = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    process.exit(got["mobile.attestation.android.serviceAccountEnc"] === process.argv[2] ? 0 : 1);
  ' "$TMP/secret-sa.json" "$SA"; then ok; else bad "android service account: not in the Secret"; fi
else
  bad "android service account: Secret render failed: $(head -1 "$TMP/render.err")"
fi
SENS=()
for k in smtpPassword ftpPassword twilioAuthToken s3AccessKeyId s3SecretAccessKey stripeSecretKey \
  stripeWebhookSecret stripeConnectWebhookSecret adyenApiKey adyenHmacKey adyenHmacKeyPrevious \
  adyenWebhookPassword recaptchaSecretKey googleMapsApiKey pncHubjectClientSecret aiAnthropicApiKey \
  aiOpenaiApiKey aiGeminiApiKey aiDeepseekApiKey; do
  SENS+=(--set "appSettings.sensitive.$k=secret-$k")
done
if helm template t "$CHART" "${S[@]}" "${SENS[@]}" --set-file "appSettings.mobile.attestation.androidServiceAccount=$TMP/sa.json" \
  > "$TMP/all.yaml" 2> "$TMP/all.err"; then
  if r=$(node -e '
    const docs = require("fs").readFileSync(process.argv[1], "utf8").split(/^---$/m);
    const hits = [];
    for (const d of docs) {
      if (!/^kind: ConfigMap$/m.test(d)) continue;
      const name = (d.match(/^  name: (.+)$/m) || [])[1];
      for (const m of d.matchAll(/["\x27]?([A-Za-z0-9_.-]*Enc)["\x27]?\s*:/g)) hits.push(name + " " + m[1]);
      if (d.includes("PRIVATE KEY") || d.includes("secret-")) hits.push(name + " holds a secret value");
    }
    if (hits.length) { console.log(hits.join(", ")); process.exit(1); }
  ' "$TMP/all.yaml"); then ok; else bad "ConfigMap holds a secret: $r"; fi
else
  bad "full render with secrets: $(head -1 "$TMP/all.err")"
fi
expect_fail "android service account with existingSecret" 'add the key mobile.attestation.android.serviceAccountEnc' \
  --set appSettings.sensitive.existingSecret=ext --set-file "appSettings.mobile.attestation.androidServiceAccount=$TMP/sa.json"

# Guest start limits per client IP: empty keeps the dashboard value, a whole
# number from 0 to 10000 is written, anything else fails.
if render "$TMP/guest-default.json"; then
  if r=$(expect_json "$TMP/guest-default.json" '{"guest.startsPerIpPerHour":"","guest.declinesPerIpPerHour":""}'); then ok; else bad "guest limits default: $r"; fi
else
  bad "guest limits default: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/guest-set.json" --set appSettings.guest.startsPerIpPerHour=0 --set appSettings.guest.declinesPerIpPerHour=10000; then
  if r=$(expect_json "$TMP/guest-set.json" '{"guest.startsPerIpPerHour":0,"guest.declinesPerIpPerHour":10000}'); then ok; else bad "guest limits set: $r"; fi
else
  bad "guest limits set: render failed: $(head -1 "$TMP/render.err")"
fi
expect_fail "guest.startsPerIpPerHour" 'appSettings.guest.startsPerIpPerHour "10001" is not supported' --set appSettings.guest.startsPerIpPerHour=10001
expect_fail "guest.declinesPerIpPerHour" 'appSettings.guest.declinesPerIpPerHour "-1" is not supported' --set appSettings.guest.declinesPerIpPerHour=-1


# Deployment values set only deployment settings. The defaults render only
# deployment keys, every one the settings job writes (scripts/lib/setting-ownership.mjs).
if render "$TMP/deploy-default.json"; then
  if node -e '
    const got = Object.keys(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")));
    const exact = new Set(["notifications.webhookAllowedPrivateHosts", "guest.startsPerIpPerHour",
      "guest.declinesPerIpPerHour", "system.updateCheckEnabled"]);
    const other = got.filter((k) => !exact.has(k) && !/^(s3|mobile)\./.test(k));
    const secrets = got.filter((k) => k.endsWith("Enc"));
    if (secrets.length) { console.log("secret keys rendered: " + secrets.join(", ")); process.exit(1); }
    if (other.length) { console.log("dashboard keys rendered: " + other.join(", ")); process.exit(1); }
    if (!got.includes("s3.bucket") || !got.includes("mobile.app.urlSchemes")) process.exit(1);
  ' "$TMP/deploy-default.json"; then ok; else bad "defaults: a dashboard key is rendered"; fi
else
  bad "defaults: render failed: $(head -1 "$TMP/render.err")"
fi
# The Secret holds only secrets (keys ending in Enc).
if render_secret "$TMP/secret-only.json" --set appSettings.sensitive.stripeSecretKey=sk_test \
  --set appSettings.sensitive.stripePublishableKey=pk_test --set appSettings.sensitive.recaptchaSiteKey=site \
  --set appSettings.sensitive.twilioAccountSid=AC1 --set appSettings.sensitive.pncHubjectBaseUrl=https://h.example; then
  if r=$(expect_json "$TMP/secret-only.json" '{"stripe.secretKeyEnc":"sk_test"}'); then ok; else bad "secret only: $r"; fi
  if node -e '
    const got = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    process.exit(Object.keys(got).every((k) => k.endsWith("Enc")) ? 0 : 1);
  ' "$TMP/secret-only.json"; then ok; else bad "secret only: a key without Enc is rendered"; fi
else
  bad "secret only: render failed: $(head -1 "$TMP/render.err")"
fi

# A values file that sets dashboard settings (an older values file, or helm
# upgrade --reuse-values) renders none of them, and the install notes list each
# one with where to set it. helm template does not render NOTES.txt, so a copy of
# the chart gets a ConfigMap that shows the helpers.
MOVED_CHART="$TMP/moved-chart"
cp -R "$CHART" "$MOVED_CHART"
cat > "$MOVED_CHART/templates/zz-moved.yaml" <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: moved-settings
data:
  moved: {{ include "evtivity-csms.movedSettings" . | quote }}
  {{- range $path := splitList "\n" (include "evtivity-csms.movedSettings" . | trim) }}
  {{- if $path }}
  {{ $path | replace "." "_" }}: {{ include "evtivity-csms.settingPlace" $path | quote }}
  {{- end }}
  {{- end }}
YAML
moved() {
  helm template t "$MOVED_CHART" "${S[@]}" --show-only templates/zz-moved.yaml "$@" > "$TMP/moved.yaml" 2> "$TMP/moved.err"
}
cat > "$TMP/business.yaml" <<'YAML'
appSettings:
  company:
    name: Old Values Co
    taxId: DE123456789
  security:
    mfaRequired: all
  ocpp:
    heartbeatInterval: 900
  s3:
    bucket: files
YAML
if render "$TMP/business.json" -f "$TMP/business.yaml"; then
  if node -e '
    const got = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const rendered = ["company.name", "company.taxId", "security.mfa.required", "ocpp.heartbeatInterval"].filter((k) => k in got);
    if (rendered.length || got["s3.bucket"] !== "files") { console.log(rendered.join(", ")); process.exit(1); }
  ' "$TMP/business.json"; then ok; else bad "business values: rendered"; fi
else
  # company.taxId warns instead of failing the render.
  bad "business values: render failed: $(head -1 "$TMP/render.err")"
fi
if moved -f "$TMP/business.yaml"; then
  for want in 'appSettings_company_name: "Settings > Company Info"' 'appSettings_company_taxId: "Settings > Company Info"' \
    'appSettings_security_mfaRequired: "Settings > Security"' \
    'appSettings_ocpp_heartbeatInterval: "Settings > Integrations & Features > OCPP"'; do
    if grep -qF "$want" "$TMP/moved.yaml"; then ok; else bad "notes: missing $want"; fi
  done
  if grep -q 's3' "$TMP/moved.yaml"; then bad "notes: a deployment key is listed"; else ok; fi
else
  bad "notes: render failed: $(head -1 "$TMP/moved.err")"
fi
# The chart defaults list nothing; deployment values and secrets are never listed.
if moved --set appSettings.sensitive.stripeSecretKey=sk --set appSettings.guest.startsPerIpPerHour=5 \
  --set appSettings.system.updateCheckEnabled=false --set 'appSettings.notifications.webhookAllowedPrivateHosts[0]=hooks.internal'; then
  if grep -q 'moved: ""' "$TMP/moved.yaml"; then ok; else bad "notes: defaults list a setting"; fi
else
  bad "notes defaults: render failed: $(head -1 "$TMP/moved.err")"
fi
# A publishable value of the sensitive block is a dashboard setting too.
if moved --set appSettings.sensitive.recaptchaSiteKey=site; then
  if grep -qF 'appSettings_sensitive_recaptchaSiteKey: "Settings > Security > reCAPTCHA"' "$TMP/moved.yaml"; then ok; else
    bad "notes: recaptchaSiteKey not listed"
  fi
else
  bad "notes recaptcha: render failed: $(head -1 "$TMP/moved.err")"
fi

# ignored-settings.json of the configmap: the names the settings job logs and records
# as ignored, without the appSettings prefix. Names only: no value, also for secrets.
render_ignored() {
  helm template t "$CHART" "${S[@]}" --show-only templates/app-settings-configmap.yaml "$@" > "$TMP/render.yaml" 2> "$TMP/render.err" || return 1
  node -e '
    const doc = require("fs").readFileSync(process.argv[1], "utf8");
    const body = doc.split("\n  ignored-settings.json: |\n")[1].split("\n  settings.json: |\n")[0];
    process.stdout.write(JSON.stringify(JSON.parse(body)));
  ' "$TMP/render.yaml"
}
if got=$(render_ignored -f "$TMP/business.yaml" --set-string appSettings.sensitive.twilioAccountSid=AC_SECRET_SID \
  --set-string appSettings.sensitive.stripeSecretKey=sk_live_SECRET --set-string appSettings.s3.region=eu-west-1); then
  want='["company.name","company.taxId","ocpp.heartbeatInterval","security.mfaRequired","sensitive.twilioAccountSid"]'
  if [ "$got" = "$want" ]; then ok; else bad "ignored names: got $got, want $want"; fi
  for value in 'Old Values Co' DE123456789 '"all"' 900 AC_SECRET_SID sk_live_SECRET stripeSecretKey eu-west-1 files; do
    if grep -qF -- "$value" <<< "$got"; then bad "ignored names: $value is in the list"; else ok; fi
  done
else
  bad "ignored names: render failed: $(head -1 "$TMP/render.err")"
fi
if got=$(render_ignored --set appSettings.sensitive.stripeSecretKey=sk --set appSettings.guest.startsPerIpPerHour=5); then
  if [ "$got" = '[]' ]; then ok; else bad "ignored names: defaults list $got"; fi
else
  bad "ignored names defaults: render failed: $(head -1 "$TMP/render.err")"
fi

# The settings removed in v0.1.53 (nothing read them): an old values file that still sets them
# renders nothing, and NOTES lists them as removed, with no place to set them.
cat > "$TMP/unused.yaml" <<'YAML'
appSettings:
  system:
    name: Old Name
  notifications:
    emailEnabled: true
  ocpp:
    commandRetryMaxAttempts: 3
    commandRetryBaseDelayMs: 1000
    commandRetryMaxDelayMs: 30000
YAML
if render "$TMP/unused.json" -f "$TMP/unused.yaml"; then
  if node -e '
    const got = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const keys = ["system.name", "notifications.emailEnabled", "ocpp.commandRetryMaxAttempts",
      "ocpp.commandRetryBaseDelayMs", "ocpp.commandRetryMaxDelayMs"].filter((k) => k in got);
    process.exit(keys.length ? 1 : 0);
  ' "$TMP/unused.json"; then ok; else bad "unused settings: rendered"; fi
else
  bad "unused settings: render failed: $(head -1 "$TMP/render.err")"
fi
if moved -f "$TMP/unused.yaml"; then
  for want in 'appSettings_system_name: ""' 'appSettings_notifications_emailEnabled: ""' \
    'appSettings_ocpp_commandRetryMaxAttempts: ""' 'appSettings_ocpp_commandRetryMaxDelayMs: ""'; do
    if grep -qF "$want" "$TMP/moved.yaml"; then ok; else bad "notes: removed setting not listed: $want"; fi
  done
else
  bad "notes unused: render failed: $(head -1 "$TMP/moved.err")"
fi

# The settings job runs the shared apply script of the migrate image.
if helm template t "$CHART" "${S[@]}" --show-only templates/seed-settings-job.yaml > "$TMP/job.yaml" 2> "$TMP/job.err"; then
  if grep -q 'scripts/apply-config-settings.mjs' "$TMP/job.yaml" && grep -q '/etc/sensitive-settings/sensitive-settings.json' "$TMP/job.yaml" \
    && grep -A1 -- '- --ignored' "$TMP/job.yaml" | grep -q '/etc/app-settings/ignored-settings.json' \
    && ! grep -q 'input-type=module' "$TMP/job.yaml"; then ok; else bad "settings job: not the apply script"; fi
else
  bad "settings job: render failed: $(head -1 "$TMP/job.err")"
fi

# Secrets in plain values of the SIM and payment terminal groups stay refused.
expect_fail "sim.oneNceClientSecret" 'appSettings.sim.oneNceClientSecret is not supported' --set-string appSettings.sim.oneNceClientSecret=secret
for name in idtechApiKey idtechApiSecret idtechWebhookSecret; do
  expect_fail "paymentTerminals.$name" "appSettings.paymentTerminals.$name is not supported" --set-string "appSettings.paymentTerminals.$name=secret"
done

# WEBAUTHN_RP_ID (api.env.webauthnRpId): unset by default, the CSMS host or a
# parent domain renders, anything else fails the render.
rp_render() {
  helm template t "$CHART" "${S[@]}" --show-only templates/configmap.yaml "$@" > "$TMP/rp.yaml" 2> "$TMP/rp.err"
}
if rp_render; then
  if grep -q 'WEBAUTHN_RP_ID' "$TMP/rp.yaml"; then bad "webauthnRpId default: rendered"; else ok; fi
else
  bad "webauthnRpId default: render failed: $(head -1 "$TMP/rp.err")"
fi
for rp in evtivity.local csms.evtivity.local; do
  if rp_render --set api.env.webauthnRpId=$rp; then
    if grep -q "WEBAUTHN_RP_ID: \"$rp\"" "$TMP/rp.yaml"; then ok; else bad "webauthnRpId $rp: not rendered"; fi
  else
    bad "webauthnRpId $rp: render failed: $(head -1 "$TMP/rp.err")"
  fi
done
# Case does not matter, as for the API and the CDK config: it renders lowercased.
if rp_render --set api.env.webauthnRpId=EVtivity.Local; then
  if grep -q 'WEBAUTHN_RP_ID: "evtivity.local"' "$TMP/rp.yaml"; then ok; else bad "webauthnRpId EVtivity.Local: not lowercased"; fi
else
  bad "webauthnRpId EVtivity.Local: render failed: $(head -1 "$TMP/rp.err")"
fi
for spec in 'other.example|must be the CSMS host' 'https://evtivity.local|must be a domain name' 'evtivity.local:443|must be a domain name' 'vtivity.local|must be the CSMS host' 'local|at least two labels' '10.0.0.5|not an IP address'; do
  rp="${spec%%|*}"
  want="${spec#*|}"
  if rp_render --set "api.env.webauthnRpId=$rp"; then
    bad "webauthnRpId $rp: render passed"
  elif grep -q "$want" "$TMP/rp.err"; then ok; else
    bad "webauthnRpId $rp: wrong error: $(head -1 "$TMP/rp.err")"
  fi
done

# Browsers refuse passkeys on an IP address, so an RP ID with an IP CSMS host fails too.
if rp_render --set "gatewayAPI.routes[0].host=192.168.1.10" --set "gatewayAPI.routes[0].rules[0].path=/" \
  --set "gatewayAPI.routes[0].rules[0].service=csms" --set api.env.webauthnRpId=evtivity.local; then
  bad "webauthnRpId with an IP CSMS host: render passed"
elif grep -q 'is an IP address' "$TMP/rp.err"; then ok; else
  bad "webauthnRpId with an IP CSMS host: wrong error: $(head -1 "$TMP/rp.err")"
fi

# The passkey note of NOTES.txt (helper evtivity-csms.passkeyPortalNote) reads the
# portal host from the rendered PORTAL_URL. helm template does not render NOTES.txt,
# so a copy of the chart gets a ConfigMap that shows the helper.
NOTE_CHART="$TMP/note-chart"
cp -R "$CHART" "$NOTE_CHART"
cat > "$NOTE_CHART/templates/zz-passkey-note.yaml" <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: passkey-note
data:
  note: {{ include "evtivity-csms.passkeyPortalNote" . | quote }}
YAML
cat > "$TMP/ip-portal.yaml" <<'YAML'
gatewayAPI:
  routes:
    - host: csms.evtivity.local
      rules:
        - path: /
          service: csms
    - host: 192.168.1.20
      rules:
        - path: /
          service: portal
YAML
note() {
  helm template t "$NOTE_CHART" "${S[@]}" --show-only templates/zz-passkey-note.yaml "$@" > "$TMP/note.yaml" 2> "$TMP/note.err"
}
if note --set api.env.webauthnRpId=evtivity.local; then
  if grep -q 'note: ""' "$TMP/note.yaml"; then ok; else bad "passkey note: parent domain of the portal: note shown"; fi
else
  bad "passkey note: parent domain: render failed: $(head -1 "$TMP/note.err")"
fi
if note --set api.env.webauthnRpId=csms.evtivity.local; then
  if grep -q 'is not the portal host portal.evtivity.local or a parent domain of it' "$TMP/note.yaml"; then ok; else
    bad "passkey note: CSMS-only RP ID: portal note missing"
  fi
else
  bad "passkey note: CSMS-only RP ID: render failed: $(head -1 "$TMP/note.err")"
fi
if note --set api.env.webauthnRpId=csms.evtivity.local -f "$TMP/ip-portal.yaml"; then
  if grep -q 'the portal is served from the IP address 192.168.1.20' "$TMP/note.yaml"; then ok; else
    bad "passkey note: IP portal: note missing"
  fi
else
  bad "passkey note: IP portal: render failed: $(head -1 "$TMP/note.err")"
fi
if note; then
  if grep -q 'note: ""' "$TMP/note.yaml"; then ok; else bad "passkey note: no RP ID: note shown"; fi
else
  bad "passkey note: no RP ID: render failed: $(head -1 "$TMP/note.err")"
fi

# SIM_PROVIDER_TEST_BASE_URL (the SIM provider mock) is for the local Compose
# stack only: any chart value for it fails the render.
sim_cm_render() {
  helm template t "$CHART" "${S[@]}" --show-only templates/configmap.yaml "$@" > "$TMP/simcm.yaml" 2> "$TMP/simcm.err"
}
if sim_cm_render; then
  if grep -q 'SIM_PROVIDER_TEST_BASE_URL' "$TMP/simcm.yaml"; then bad "SIM mock default: rendered"; else ok; fi
else
  bad "SIM mock default: render failed: $(head -1 "$TMP/simcm.err")"
fi
for spec in 'simProviders.testBaseUrl|simProviders.testBaseUrl is not supported' 'api.env.simProviderTestBaseUrl|api.env.simProviderTestBaseUrl is not supported' 'ocpp.env.simProviderTestBaseUrl|ocpp.env.simProviderTestBaseUrl is not supported' 'worker.env.simProviderTestBaseUrl|worker.env.simProviderTestBaseUrl is not supported' 'ocpi.env.simProviderTestBaseUrl|ocpi.env.simProviderTestBaseUrl is not supported'; do
  key="${spec%%|*}"
  want="${spec#*|}"
  for value in 'http://sim-mock:8080' ''; do
    if sim_cm_render --set "$key=$value"; then
      bad "SIM mock $key=$value: render passed"
    elif grep -qF "$want" "$TMP/simcm.err"; then ok; else
      bad "SIM mock $key=$value: wrong error: $(head -1 "$TMP/simcm.err")"
    fi
  done
done

# PAYMENT_TERMINALS_ALLOW_SIMULATED follows paymentTerminals.allowSimulatedProvider
# (false by default), and PAYMENT_TERMINAL_TEST_BASE_URL (the terminal mock) is
# for the local Compose stack only: any chart value for it fails the render.
if sim_cm_render; then
  if grep -q 'PAYMENT_TERMINALS_ALLOW_SIMULATED: "false"' "$TMP/simcm.yaml"; then ok; else bad "terminal simulated default: not false"; fi
  if grep -q 'PAYMENT_TERMINAL_TEST_BASE_URL' "$TMP/simcm.yaml"; then bad "terminal mock default: rendered"; else ok; fi
else
  bad "terminal default: render failed: $(head -1 "$TMP/simcm.err")"
fi
if sim_cm_render --set paymentTerminals.allowSimulatedProvider=true; then
  if grep -q 'PAYMENT_TERMINALS_ALLOW_SIMULATED: "true"' "$TMP/simcm.yaml"; then ok; else bad "terminal simulated on: not true"; fi
else
  bad "terminal simulated on: render failed: $(head -1 "$TMP/simcm.err")"
fi
if sim_cm_render --set-string paymentTerminals.allowSimulatedProvider=yes; then
  bad "terminal simulated string: render passed"
elif grep -qF 'paymentTerminals.allowSimulatedProvider "yes" is not supported' "$TMP/simcm.err"; then ok; else
  bad "terminal simulated string: wrong error: $(head -1 "$TMP/simcm.err")"
fi
# ENERGY_ASSETS_ALLOW_SIMULATED follows loadManagement.allowSimulatedEnergyAssets
# (false by default) and takes a boolean only.
if sim_cm_render; then
  if grep -q 'ENERGY_ASSETS_ALLOW_SIMULATED: "false"' "$TMP/simcm.yaml"; then ok; else bad "energy assets simulated default: not false"; fi
else
  bad "energy assets default: render failed: $(head -1 "$TMP/simcm.err")"
fi
if sim_cm_render --set loadManagement.allowSimulatedEnergyAssets=true; then
  if grep -q 'ENERGY_ASSETS_ALLOW_SIMULATED: "true"' "$TMP/simcm.yaml"; then ok; else bad "energy assets simulated on: not true"; fi
else
  bad "energy assets simulated on: render failed: $(head -1 "$TMP/simcm.err")"
fi
if sim_cm_render --set-string loadManagement.allowSimulatedEnergyAssets=yes; then
  bad "energy assets simulated string: render passed"
elif grep -qF 'loadManagement.allowSimulatedEnergyAssets "yes" is not supported' "$TMP/simcm.err"; then ok; else
  bad "energy assets simulated string: wrong error: $(head -1 "$TMP/simcm.err")"
fi
# The demo seed job reads the same value, so it stores simulated telemetry only
# where the API and worker compute it.
if helm template t "$CHART" "${S[@]}" --show-only templates/seed-demo-job.yaml \
  --set seedDemo.enabled=true --set seedDemo.confirmed=true \
  --set payments.allowSimulatedProvider=true > "$TMP/seeddemo.yaml" 2> "$TMP/seeddemo.err"; then
  if grep -A4 'name: ENERGY_ASSETS_ALLOW_SIMULATED' "$TMP/seeddemo.yaml" | grep -q 'key: ENERGY_ASSETS_ALLOW_SIMULATED'; then ok; else
    bad "seed demo job: ENERGY_ASSETS_ALLOW_SIMULATED not taken from the ConfigMap"
  fi
else
  bad "seed demo job: render failed: $(head -1 "$TMP/seeddemo.err")"
fi
for spec in 'paymentTerminals.testBaseUrl|paymentTerminals.testBaseUrl is not supported' 'api.env.paymentTerminalTestBaseUrl|api.env.paymentTerminalTestBaseUrl is not supported' 'ocpp.env.paymentTerminalTestBaseUrl|ocpp.env.paymentTerminalTestBaseUrl is not supported' 'worker.env.paymentTerminalTestBaseUrl|worker.env.paymentTerminalTestBaseUrl is not supported' 'ocpi.env.paymentTerminalTestBaseUrl|ocpi.env.paymentTerminalTestBaseUrl is not supported'; do
  key="${spec%%|*}"
  want="${spec#*|}"
  for value in 'http://terminal-mock:8080' ''; do
    if sim_cm_render --set "$key=$value"; then
      bad "terminal mock $key=$value: render passed"
    elif grep -qF "$want" "$TMP/simcm.err"; then ok; else
      bad "terminal mock $key=$value: wrong error: $(head -1 "$TMP/simcm.err")"
    fi
  done
done

# Data retention is set in the CSMS under Settings > Data Retention (v0.1.48):
# the chart renders no retention setting and refuses every old value.
RETENTION_KEYS='["audit.retentionDays","refreshTokens.retentionDays","logs.access.retentionDays",
"logs.ocppMessage.retentionDays","logs.domainEvents.retentionDays","logs.meterValues.retentionDays",
"logs.connection.retentionDays","logs.notifications.retentionDays","logs.securityEvents.retentionDays",
"logs.portStatus.retentionDays","logs.workerJob.retentionDays","logs.loadAllocation.retentionDays",
"logs.loginAudit.retentionDays","sim.sessions.retentionDays","ai.conversationRetentionDays",
"aiInsights.retentionDays"]'
if render "$TMP/retention-default.json"; then
  if node -e '
    const got = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const present = JSON.parse(process.argv[2]).filter((k) => k in got);
    if (present.length) { console.log("rendered " + present.join(", ")); process.exit(1); }
  ' "$TMP/retention-default.json" "$RETENTION_KEYS"; then ok; else bad "retention default: keys rendered"; fi
else
  bad "retention default: render failed: $(head -1 "$TMP/render.err")"
fi
for v in audit.retentionDays=730 refreshTokens.retentionDays=14 logs.accessRetentionDays=7 \
  logs.ocppMessageRetentionDays=14 logs.domainEventsRetentionDays=7 logs.meterValuesRetentionDays=0 \
  logs.connectionRetentionDays=60 logs.notificationsRetentionDays=60 logs.securityEventsRetentionDays=180 \
  logs.portStatusRetentionDays=7 logs.workerJobRetentionDays=7 logs.loadAllocationRetentionDays=30 \
  logs.loginAuditRetentionDays=30 sim.sessionsRetentionDays=90 ai.conversationRetentionDays=30 \
  aiInsights.retentionDays=90; do
  expect_fail "removed $v" "appSettings.${v%%=*} was removed: data retention is set in the CSMS under Settings > Data Retention" --set "appSettings.$v"
done
# An older release's default values (helm upgrade --reuse-values) render as they are:
# they equal what the older chart wrote, so the guard ignores them.
printf 'appSettings:\n  audit:\n    retentionDays: 1095\n  refreshTokens:\n    retentionDays: 30\n  logs:\n    accessRetentionDays: 30\n    ocppMessageRetentionDays: 30\n    domainEventsRetentionDays: 30\n    meterValuesRetentionDays: 90\n    connectionRetentionDays: 90\n    notificationsRetentionDays: 90\n    securityEventsRetentionDays: 365\n    portStatusRetentionDays: 30\n    workerJobRetentionDays: 30\n    loadAllocationRetentionDays: 90\n    loginAuditRetentionDays: 90\n  sim:\n    sessionsRetentionDays: ""\n  ai:\n    conversationRetentionDays: ""\n  aiInsights:\n    retentionDays: ""\n' > "$TMP/retention-old.yaml"
if render "$TMP/retention-old.json" -f "$TMP/retention-old.yaml"; then
  if node -e '
    const got = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const present = JSON.parse(process.argv[2]).filter((k) => k in got);
    if (present.length) { console.log("rendered " + present.join(", ")); process.exit(1); }
  ' "$TMP/retention-old.json" "$RETENTION_KEYS"; then ok; else bad "retention old defaults: keys rendered"; fi
else
  bad "retention old defaults: render failed: $(head -1 "$TMP/render.err")"
fi
# A changed value carried by --reuse-values renders once the groups are cleared.
if render "$TMP/retention-cleared.json" --set appSettings.logs=null --set appSettings.audit=null \
  --set appSettings.refreshTokens=null; then ok; else
  bad "retention cleared: render failed: $(head -1 "$TMP/render.err")"
fi

# api.env.trustProxy is required behind an HTTPS gateway or one the chart does not create (R2-L3).
for v in 'gatewayAPI.gateway.listeners[0].protocol=HTTPS' 'gatewayAPI.gateway.create=false'; do
  if helm template t "$CHART" "${S[@]}" --set "$v" --set 'gatewayAPI.parentRefs[0].name=gw' > /dev/null 2> "$TMP/tp.err"; then
    bad "trustProxy: $v rendered without api.env.trustProxy"
  elif grep -q 'api.env.trustProxy is required' "$TMP/tp.err"; then ok; else
    bad "trustProxy: $v refused for another reason: $(head -1 "$TMP/tp.err")"
  fi
  if helm template t "$CHART" "${S[@]}" --set "$v" --set 'gatewayAPI.parentRefs[0].name=gw' \
    --set api.env.trustProxy=10.244.0.0/16 > /dev/null 2> "$TMP/tp.err"; then ok; else
    bad "trustProxy: $v with api.env.trustProxy refused: $(head -1 "$TMP/tp.err")"
  fi
done
# The default HTTP gateway still renders without it (the install notes warn).
if helm template t "$CHART" "${S[@]}" > /dev/null 2> "$TMP/tp.err"; then ok; else
  bad "trustProxy: the default HTTP gateway refused: $(head -1 "$TMP/tp.err")"
fi

# OCPP_WS_COMPRESSION renders true or false as set (true by default), anything else fails.
for want in true false; do
  helm template t "$CHART" "${S[@]}" --show-only templates/configmap.yaml \
    --set "ocpp.env.wsCompression=$want" > "$TMP/ws.yaml" 2> "$TMP/ws.err"
  if grep -q "OCPP_WS_COMPRESSION: \"$want\"" "$TMP/ws.yaml"; then ok; else
    bad "OCPP_WS_COMPRESSION $want: $(head -1 "$TMP/ws.err")"
  fi
done
if helm template t "$CHART" "${S[@]}" --show-only templates/configmap.yaml --set-string ocpp.env.wsCompression=yes > /dev/null 2> "$TMP/ws.err"; then
  bad "ocpp.env.wsCompression yes rendered"
elif grep -q 'ocpp.env.wsCompression "yes" is not supported' "$TMP/ws.err"; then ok; else
  bad "ocpp.env.wsCompression refused for another reason: $(head -1 "$TMP/ws.err")"
fi

# Object storage provider: empty keeps the dashboard value (no key rendered), set
# values render, and the endpoint and private host rules of the API fail the render.
STORAGE_KEYS='["s3.provider","s3.endpoint","s3.forcePathStyle","s3.allowedPrivateHosts"]'
if render "$TMP/storage-default.json"; then
  if node -e '
    const got = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const present = JSON.parse(process.argv[2]).filter((k) => k in got);
    if (present.length) { console.log("rendered " + present.join(", ")); process.exit(1); }
  ' "$TMP/storage-default.json" "$STORAGE_KEYS"; then ok; else bad "storage default: keys rendered"; fi
else
  bad "storage default: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/storage-old.json" --set appSettings.s3=null; then ok; else
  bad "storage without the block: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/storage-aws.json" --set appSettings.s3.provider=s3 --set appSettings.s3.forcePathStyle=false; then
  if r=$(expect_json "$TMP/storage-aws.json" '{"s3.provider":"s3","s3.forcePathStyle":false}'); then ok; else bad "storage aws: $r"; fi
else
  bad "storage aws: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/storage-public.json" --set appSettings.s3.provider=s3-compatible --set appSettings.s3.endpoint=https://S3.Wasabisys.com/; then
  if r=$(expect_json "$TMP/storage-public.json" '{"s3.provider":"s3-compatible","s3.endpoint":"https://s3.wasabisys.com"}'); then ok; else bad "storage public: $r"; fi
else
  bad "storage public: render failed: $(head -1 "$TMP/render.err")"
fi
printf 'appSettings:\n  s3:\n    provider: s3-compatible\n    endpoint: http://minio.internal:9000\n    forcePathStyle: true\n    allowedPrivateHosts: [" MinIO.internal ", minio.internal, 10.0.0.5]\n' > "$TMP/storage-values.yaml"
if render "$TMP/storage-private.json" -f "$TMP/storage-values.yaml"; then
  if r=$(expect_json "$TMP/storage-private.json" '{"s3.provider":"s3-compatible","s3.endpoint":"http://minio.internal:9000","s3.forcePathStyle":true,"s3.allowedPrivateHosts":["minio.internal","10.0.0.5"]}'); then ok; else bad "storage private: $r"; fi
else
  bad "storage private: render failed: $(head -1 "$TMP/render.err")"
fi
expect_fail "s3.provider" 'appSettings.s3.provider "gcs" is not supported' --set appSettings.s3.provider=gcs
# Cloudflare R2: only the S3 API URL of an account, rendered as https://<host> without a
# trailing dot or bucket, path-style on and no private hosts (validateR2Endpoint in the API).
R2_ID=0123456789abcdef0123456789abcdef
if render "$TMP/storage-r2.json" --set appSettings.s3.provider=r2 --set "appSettings.s3.endpoint=https://${R2_ID}.R2.CloudflareStorage.com./my-bucket/" --set appSettings.s3.bucket=my-bucket; then
  if r=$(expect_json "$TMP/storage-r2.json" "{\"s3.provider\":\"r2\",\"s3.endpoint\":\"https://${R2_ID}.r2.cloudflarestorage.com\",\"s3.forcePathStyle\":true,\"s3.allowedPrivateHosts\":[]}"); then ok; else bad "storage r2: $r"; fi
else
  bad "storage r2: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/storage-r2-eu.json" --set appSettings.s3.provider=r2 --set "appSettings.s3.endpoint=https://${R2_ID}.eu.r2.cloudflarestorage.com"; then
  if r=$(expect_json "$TMP/storage-r2-eu.json" "{\"s3.endpoint\":\"https://${R2_ID}.eu.r2.cloudflarestorage.com\"}"); then ok; else bad "storage r2 eu: $r"; fi
else
  bad "storage r2 eu: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/storage-r2-us.json" --set appSettings.s3.provider=r2 --set "appSettings.s3.endpoint=https://${R2_ID}.us.r2.cloudflarestorage.com"; then
  if r=$(expect_json "$TMP/storage-r2-us.json" "{\"s3.endpoint\":\"https://${R2_ID}.us.r2.cloudflarestorage.com\"}"); then ok; else bad "storage r2 us: $r"; fi
else
  bad "storage r2 us: render failed: $(head -1 "$TMP/render.err")"
fi
expect_fail "r2 without endpoint" 'provider r2 needs appSettings.s3.endpoint' --set appSettings.s3.provider=r2
for ep in "http://${R2_ID}.r2.cloudflarestorage.com" "https://${R2_ID}.r2.cloudflarestorage.com:8443" "https://user:pw@${R2_ID}.r2.cloudflarestorage.com" "https://${R2_ID}.r2.cloudflarestorage.com/?x=1" "https://${R2_ID}.r2.cloudflarestorage.com/b/key" "https://${R2_ID}.asia.r2.cloudflarestorage.com" "https://x.${R2_ID}.r2.cloudflarestorage.com" "https://${R2_ID}.r2.cloudflarestorage.com.evil.example" 'https://pub-0123456789abcdef0123456789abcdef.r2.dev' 'https://s3.example.com' 'https://169.254.169.254'; do
  expect_fail "r2 endpoint $ep" 'is not supported for r2' --set appSettings.s3.provider=r2 --set "appSettings.s3.endpoint=$ep"
done
expect_fail "r2 endpoint of another bucket" 'names the bucket "other-bucket"' --set appSettings.s3.provider=r2 --set "appSettings.s3.endpoint=https://${R2_ID}.r2.cloudflarestorage.com/other-bucket" --set appSettings.s3.bucket=my-bucket
expect_fail "r2 with private hosts" 'is not used by r2' --set appSettings.s3.provider=r2 --set "appSettings.s3.endpoint=https://${R2_ID}.r2.cloudflarestorage.com" --set 'appSettings.s3.allowedPrivateHosts={minio.internal}'
expect_fail "r2 path-style false" 'always uses path-style' --set appSettings.s3.provider=r2 --set "appSettings.s3.endpoint=https://${R2_ID}.r2.cloudflarestorage.com" --set appSettings.s3.forcePathStyle=false
expect_fail "s3.forcePathStyle string" 'appSettings.s3.forcePathStyle "yes" is not supported' --set-string appSettings.s3.forcePathStyle=yes
expect_fail "s3-compatible without endpoint" 'needs appSettings.s3.endpoint' --set appSettings.s3.provider=s3-compatible
expect_fail "s3 with endpoint" 'used by s3-compatible only' --set appSettings.s3.provider=s3 --set appSettings.s3.endpoint=https://s3.example.com
expect_fail "endpoint without provider" 'need appSettings.s3.provider s3-compatible or r2' --set appSettings.s3.endpoint=https://s3.example.com
for ep in 'https://user:pw@s3.example.com' 'https://s3.example.com/bucket' 'https://s3.example.com?x=1' 'ftp://s3.example.com'; do
  expect_fail "s3.endpoint $ep" 'is not supported. Use the origin' --set appSettings.s3.provider=s3-compatible --set "appSettings.s3.endpoint=$ep"
done
expect_fail "s3.endpoint http public" 'must use https on a public host' --set appSettings.s3.provider=s3-compatible --set appSettings.s3.endpoint=http://s3.example.com
for ep in 'https://10.0.0.5' 'https://localhost:9000' 'https://minio.internal' 'https://[fd12::1]'; do
  expect_fail "s3.endpoint private $ep" 'names a private or internal host' --set appSettings.s3.provider=s3-compatible --set "appSettings.s3.endpoint=$ep"
done
for ep in 'http://169.254.169.254' 'http://[fd00:ec2::254]' 'http://0.0.0.0'; do
  host="${ep#http://}"; host="${host#[}"; host="${host%]}"
  expect_fail "s3.endpoint unroutable $ep" 'unroutable or cloud metadata address' --set appSettings.s3.provider=s3-compatible --set "appSettings.s3.endpoint=$ep" --set "appSettings.s3.allowedPrivateHosts={$host}"
done
expect_fail "s3.allowedPrivateHosts scheme" 'is not a host name or IP address' --set appSettings.s3.provider=s3-compatible --set appSettings.s3.endpoint=https://s3.example.com --set 'appSettings.s3.allowedPrivateHosts={http://minio.local}'
expect_fail "s3.allowedPrivateHosts too many" 'more than 20 hosts' --set appSettings.s3.provider=s3-compatible --set appSettings.s3.endpoint=https://s3.example.com --set "appSettings.s3.allowedPrivateHosts={$(seq -s, -f 'h%g.example' 1 21)}"
expect_fail "s3.allowedPrivateHosts string" 'must be a list of host names' --set appSettings.s3.provider=s3-compatible --set appSettings.s3.endpoint=https://s3.example.com --set-string appSettings.s3.allowedPrivateHosts=minio.local

# storage.imgSrc: the origins go into the CSP img-src of both nginx ConfigMaps;
# anything that is not scheme://host[:port] fails the render. Every location that
# sets its own headers repeats them: the CSMS has four (the .mjs assets location
# included), the portal five (the two mobile app link files included).
for app in csms portal; do
  want=5
  [ "$app" = csms ] && want=4
  if helm template t "$CHART" "${S[@]}" --show-only "templates/$app-nginx-configmap.yaml" \
    --set 'storage.imgSrc=https://s3.example.com  http://minio.internal:9000 https://*.example.net' > "$TMP/csp.yaml" 2> "$TMP/csp.err"; then
    n=$(grep -c "https://\*.amazonaws.com https://s3.example.com http://minio.internal:9000 https://\*.example.net" "$TMP/csp.yaml")
    if [ "$n" -eq "$want" ]; then ok; else bad "storage.imgSrc $app: origins in $n locations, want $want"; fi
  else
    bad "storage.imgSrc $app: render failed: $(head -1 "$TMP/csp.err")"
  fi
  if helm template t "$CHART" "${S[@]}" --show-only "templates/$app-nginx-configmap.yaml" > "$TMP/csp.yaml" 2> "$TMP/csp.err" \
    && grep -q 'https://\*.amazonaws.com https://\*.' "$TMP/csp.yaml"; then ok; else
    bad "storage.imgSrc $app default: $(head -1 "$TMP/csp.err")"
  fi
done
for v in "https://s3.example.com/path" "https://s3.example.com;" "'unsafe-inline'" 'https://s3.example.com"'; do
  if helm template t "$CHART" "${S[@]}" --show-only templates/csms-nginx-configmap.yaml --set-string "storage.imgSrc=$v" > /dev/null 2> "$TMP/csp.err"; then
    bad "storage.imgSrc $v rendered"
  elif grep -q 'storage.imgSrc: invalid origin' "$TMP/csp.err"; then ok; else
    bad "storage.imgSrc $v refused for another reason: $(head -1 "$TMP/csp.err")"
  fi
done

# CSMS update check switch: empty renders no key (the dashboard value stays),
# true or false render the boolean, anything else fails.
if render "$TMP/update.json"; then
  if node -e 'const g = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.exit("system.updateCheckEnabled" in g ? 1 : 0)' "$TMP/update.json"; then ok; else bad "updateCheck default: an empty value rendered a key"; fi
else bad "updateCheck default: $(head -1 "$TMP/render.err")"; fi
if render "$TMP/update.json" --set appSettings.system.updateCheckEnabled=true; then
  if r=$(expect_json "$TMP/update.json" '{"system.updateCheckEnabled":true}'); then ok; else bad "updateCheck true: $r"; fi
else bad "updateCheck true: $(head -1 "$TMP/render.err")"; fi
if render "$TMP/update.json" --set appSettings.system.updateCheckEnabled=false; then
  if r=$(expect_json "$TMP/update.json" '{"system.updateCheckEnabled":false}'); then ok; else bad "updateCheck false: $r"; fi
else bad "updateCheck false: $(head -1 "$TMP/render.err")"; fi
expect_fail "updateCheckEnabled" 'appSettings.system.updateCheckEnabled "yes" is not supported' --set-string appSettings.system.updateCheckEnabled=yes

# Mobile app links: the two lists render as JSON arrays (empty by default) and
# a malformed entry fails the render.
FP="$(printf 'AB:%.0s' $(seq 31))AB"
if render "$TMP/links.json"; then
  if r=$(expect_json "$TMP/links.json" '{"mobile.app.iosAppIds":[],"mobile.app.androidAppLinks":[]}'); then ok; else bad "app links default: $r"; fi
else bad "app links default: $(head -1 "$TMP/render.err")"; fi
cat > "$TMP/links.yaml" <<YAML
appSettings:
  mobile:
    app:
      iosAppIds: [ABCDE12345.com.acme.charge]
      androidAppLinks:
        - packageName: com.acme.charge
          sha256CertFingerprints: ["$FP"]
YAML
if render "$TMP/links.json" -f "$TMP/links.yaml"; then
  if r=$(expect_json "$TMP/links.json" "{\"mobile.app.iosAppIds\":[\"ABCDE12345.com.acme.charge\"],\"mobile.app.androidAppLinks\":[{\"packageName\":\"com.acme.charge\",\"sha256CertFingerprints\":[\"$FP\"]}]}"); then ok; else bad "app links set: $r"; fi
else bad "app links set: $(head -1 "$TMP/render.err")"; fi
expect_fail "iosAppIds entry" 'appSettings.mobile.app.iosAppIds entry "com.acme.charge" is not an iOS app id' --set 'appSettings.mobile.app.iosAppIds[0]=com.acme.charge'
expect_fail "androidAppLinks package" 'appSettings.mobile.app.androidAppLinks packageName "acme" is not an Android application id' \
  --set 'appSettings.mobile.app.androidAppLinks[0].packageName=acme' --set "appSettings.mobile.app.androidAppLinks[0].sha256CertFingerprints[0]=$FP"
expect_fail "androidAppLinks no fingerprint" 'needs sha256CertFingerprints' --set 'appSettings.mobile.app.androidAppLinks[0].packageName=com.acme.charge'
expect_fail "androidAppLinks bad fingerprint" 'is not a SHA-256 fingerprint' \
  --set 'appSettings.mobile.app.androidAppLinks[0].packageName=com.acme.charge' --set 'appSettings.mobile.app.androidAppLinks[0].sha256CertFingerprints[0]=AB:CD'
cat > "$TMP/links-dup.yaml" <<YAML
appSettings:
  mobile:
    app:
      androidAppLinks:
        - { packageName: com.acme.charge, sha256CertFingerprints: ["$FP"] }
        - { packageName: com.acme.charge, sha256CertFingerprints: ["$FP"] }
YAML
expect_fail "androidAppLinks duplicate" 'lists "com.acme.charge" twice' -f "$TMP/links-dup.yaml"
# The portal nginx forwards exactly the two association files to the API.
if helm template t "$CHART" "${S[@]}" --show-only templates/portal-nginx-configmap.yaml > "$TMP/portal.yaml" 2> "$TMP/portal.err"; then
  if grep -q 'proxy_pass http://t-evtivity-csms-api:7102/.well-known/apple-app-site-association;' "$TMP/portal.yaml" \
    && grep -q 'proxy_pass http://t-evtivity-csms-api:7102/.well-known/assetlinks.json;' "$TMP/portal.yaml" \
    && grep -q 'location = /.well-known/apple-app-site-association {' "$TMP/portal.yaml" \
    && grep -q 'location = /.well-known/assetlinks.json {' "$TMP/portal.yaml"; then ok; else bad "portal nginx app link locations"; fi
else bad "portal nginx render: $(head -1 "$TMP/portal.err")"; fi

# WORKER_METRICS_PORT: the worker's queue depth endpoint listens only with a
# port, so the ConfigMap sets it only while monitoring is enabled (PL-L4).
if sim_cm_render --set monitoring.enabled=false; then
  if grep -q 'WORKER_METRICS_PORT' "$TMP/simcm.yaml"; then bad "worker metrics port with monitoring off: rendered"; else ok; fi
else bad "worker metrics port, monitoring off: $(head -1 "$TMP/simcm.err")"; fi
if sim_cm_render --set monitoring.enabled=true --set monitoring.grafana.adminPassword=PlaceholderPassw0rd!; then
  if grep -q 'WORKER_METRICS_PORT: "9092"' "$TMP/simcm.yaml"; then ok; else bad "worker metrics port with monitoring on: missing"; fi
else bad "worker metrics port, monitoring on: $(head -1 "$TMP/simcm.err")"; fi

echo "app settings render tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
