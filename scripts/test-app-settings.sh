#!/usr/bin/env bash
# Render tests for the AI app settings: every AI app setting the chart maps
# renders into settings.json with the value set in values, an empty value keeps
# the dashboard value (renders ""), a values file without the blocks (helm
# upgrade --reuse-values from an older release) still renders, and
# out-of-range or unknown values fail the render (TC-AI-C-09). The removed
# per-surface API keys and sampling values fail the render, and the
# per-provider API keys map to their encrypted settings in the sensitive
# settings Secret (TC-AI-C-03).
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
    const body = doc.split("settings.json: |\n")[1].replace(/^    /gm, "");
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

NEW_KEYS='["opsAi.enabled","opsAi.provider","opsAi.model","opsAi.effort","opsAi.systemPrompt",
"aiInsights.station.enabled","aiInsights.session.enabled","aiInsights.authorization.enabled",
"aiInsights.debounceSeconds","aiInsights.cooldownMinutes","aiInsights.siteIncidentThreshold",
"aiInsights.maxPerSitePerDay","aiInsights.primaryLanguage",
"aiInsights.expireAfterDays",
"aiWorkers.networkSummary.enabled","aiWorkers.stuckSessions.enabled","aiWorkers.stuckSessions.idleMinutes",
"aiWorkers.stuckSessions.useModel","aiWorkers.stuckSessions.offlineEndAfterHours",
"aiWorkers.tariffAnomalies.enabled","aiWorkers.proposalTtlHours",
"ai.mcp.enabled","ai.mcp.rateLimitPerMinute","ai.mcp.dailyCallsPerKey","ai.mcp.allowWrites",
"ai.mcp.allowedOrigins","ai.budget.companyMonthlyTokens","ai.budget.siteMonthlyTokens",
"ai.budget.siteDailyTokens","ai.budget.warnPercent",
"driverAi.enabled","driverAi.provider","driverAi.model","driverAi.effort","driverAi.systemPrompt",
"driverAi.maxCasesPerDriverPerDay","driverAi.feedbackTimeoutHours","ai.budget.driverDailyTokens",
"ai.rateLimit.driverPerMinute","aiInsights.reservation.enabled"]'
EMPTY=$(node -e 'const k = JSON.parse(process.argv[1]); console.log(JSON.stringify(Object.fromEntries(k.map((x) => [x, ""]))))' "$NEW_KEYS")

# 1. Defaults: every new key renders empty (keep the dashboard value).
if render "$TMP/default.json"; then
  if r=$(expect_json "$TMP/default.json" "$EMPTY"); then ok; else bad "defaults: $r"; fi
else
  bad "defaults: render failed: $(head -1 "$TMP/render.err")"
fi

# 2. Every new key maps to its setting.
cat > "$TMP/set.yaml" <<'EOF'
appSettings:
  opsAi:
    enabled: true
    provider: openai
    model: gpt-test
    effort: medium
    systemPrompt: "Be brief."
  aiInsights:
    station: { enabled: false }
    session: { enabled: true }
    authorization: { enabled: false }
    reservation: { enabled: false }
    debounceSeconds: 0
    cooldownMinutes: 10080
    siteIncidentThreshold: 2
    maxPerSitePerDay: 10000
    primaryLanguage: zh-TW
    expireAfterDays: 365
  aiWorkers:
    networkSummary: { enabled: true }
    stuckSessions: { enabled: true, idleMinutes: 15, useModel: true, offlineEndAfterHours: 720 }
    tariffAnomalies: { enabled: false }
    proposalTtlHours: 168
  driverAi:
    enabled: true
    provider: deepseek
    model: deepseek-test
    effort: high
    systemPrompt: "Answer briefly."
    maxCasesPerDriverPerDay: 100
    feedbackTimeoutHours: 1
  ai:
    rateLimit:
      driverPerMinute: 1000
    mcp:
      enabled: true
      rateLimitPerMinute: 10000
      dailyCallsPerKey: 10000000
      allowWrites: true
      allowedOrigins: ["https://agent.example.com", "http://localhost:3000", "https://[::1]:8443"]
    budget:
      companyMonthlyTokens: 1000000000000
      siteMonthlyTokens: 0
      siteDailyTokens: 10000000000
      warnPercent: 100
      driverDailyTokens: 0
EOF
WANT='{"opsAi.enabled":true,"opsAi.provider":"openai","opsAi.model":"gpt-test","opsAi.effort":"medium",
"opsAi.systemPrompt":"Be brief.","aiInsights.station.enabled":false,"aiInsights.session.enabled":true,
"aiInsights.authorization.enabled":false,"aiInsights.debounceSeconds":0,"aiInsights.cooldownMinutes":10080,
"aiInsights.siteIncidentThreshold":2,"aiInsights.maxPerSitePerDay":10000,"aiInsights.primaryLanguage":"zh-TW",
"aiInsights.expireAfterDays":365,"aiWorkers.networkSummary.enabled":true,"aiWorkers.stuckSessions.enabled":true,
"aiWorkers.stuckSessions.idleMinutes":15,"aiWorkers.stuckSessions.useModel":true,
"aiWorkers.stuckSessions.offlineEndAfterHours":720,
"aiWorkers.tariffAnomalies.enabled":false,"aiWorkers.proposalTtlHours":168,"ai.mcp.enabled":true,
"ai.mcp.rateLimitPerMinute":10000,"ai.mcp.dailyCallsPerKey":10000000,"ai.mcp.allowWrites":true,
"ai.mcp.allowedOrigins":["https://agent.example.com","http://localhost:3000","https://[::1]:8443"],
"ai.budget.companyMonthlyTokens":1000000000000,"ai.budget.siteMonthlyTokens":0,
"ai.budget.siteDailyTokens":10000000000,"ai.budget.warnPercent":100,
"driverAi.enabled":true,"driverAi.provider":"deepseek","driverAi.model":"deepseek-test","driverAi.effort":"high",
"driverAi.systemPrompt":"Answer briefly.","driverAi.maxCasesPerDriverPerDay":100,"driverAi.feedbackTimeoutHours":1,
"ai.budget.driverDailyTokens":0,"ai.rateLimit.driverPerMinute":1000,"aiInsights.reservation.enabled":false}'
if node -e 'const a = Object.keys(JSON.parse(process.argv[1])).sort(), b = JSON.parse(process.argv[2]).sort(); process.exit(JSON.stringify(a) === JSON.stringify(b) ? 0 : 1)' "$WANT" "$NEW_KEYS"; then ok; else bad "test data: WANT does not cover every new key"; fi
if render "$TMP/set.json" -f "$TMP/set.yaml"; then
  if r=$(expect_json "$TMP/set.json" "$WANT"); then ok; else bad "set values: $r"; fi
else
  bad "set values: render failed: $(head -1 "$TMP/render.err")"
fi

# 3. --set strings and an empty origin list.
if render "$TMP/strings.json" --set appSettings.opsAi.enabled=false --set appSettings.ai.budget.warnPercent=1 \
  --set-json 'appSettings.ai.mcp.allowedOrigins=[]'; then
  if r=$(expect_json "$TMP/strings.json" '{"opsAi.enabled":false,"ai.budget.warnPercent":1,"ai.mcp.allowedOrigins":[]}'); then ok; else bad "--set values: $r"; fi
else
  bad "--set values: render failed: $(head -1 "$TMP/render.err")"
fi

# 4. Values without the new blocks (--reuse-values from an older release).
if render "$TMP/old.json" --set appSettings.opsAi=null --set appSettings.aiInsights=null \
  --set appSettings.aiWorkers=null --set appSettings.ai.mcp=null --set appSettings.driverAi=null; then
  if r=$(expect_json "$TMP/old.json" "$EMPTY"); then ok; else bad "missing blocks: $r"; fi
else
  bad "missing blocks: render failed: $(head -1 "$TMP/render.err")"
fi

# 5. Refused values.
expect_fail "opsAi.provider" 'appSettings.opsAi.provider "azure" is not supported' --set appSettings.opsAi.provider=azure
expect_fail "opsAi.effort" 'appSettings.opsAi.effort "max" is not supported' --set appSettings.opsAi.effort=max
expect_fail "opsAi.enabled" 'appSettings.opsAi.enabled "yes" is not supported' --set-string appSettings.opsAi.enabled=yes
expect_fail "aiInsights.station.enabled" 'appSettings.aiInsights.station.enabled "1" is not supported' --set appSettings.aiInsights.station.enabled=1
expect_fail "aiInsights.primaryLanguage" 'appSettings.aiInsights.primaryLanguage "fr" is not supported' --set appSettings.aiInsights.primaryLanguage=fr
expect_fail "aiInsights.primaryLanguage ko" 'appSettings.aiInsights.primaryLanguage "ko" is not supported' --set appSettings.aiInsights.primaryLanguage=ko
expect_fail "aiWorkers.stuckSessions.useModel" 'appSettings.aiWorkers.stuckSessions.useModel "on" is not supported' --set appSettings.aiWorkers.stuckSessions.useModel=on
expect_fail "ai.mcp.enabled" 'appSettings.ai.mcp.enabled "maybe" is not supported' --set appSettings.ai.mcp.enabled=maybe
# v0.1.45: MCP writes are a switch; the proposal TTL is gone.
expect_fail "ai.mcp.allowWrites" 'appSettings.ai.mcp.allowWrites "yes" is not supported' --set-string appSettings.ai.mcp.allowWrites=yes
expect_fail "ai.mcp.proposalTtlMinutes" 'appSettings.ai.mcp.proposalTtlMinutes was removed' --set appSettings.ai.mcp.proposalTtlMinutes=30
# v0.1.45: driver support and reservation insights (TC-CFG-05).
expect_fail "driverAi.provider" 'appSettings.driverAi.provider "azure" is not supported' --set appSettings.driverAi.provider=azure
expect_fail "driverAi.effort" 'appSettings.driverAi.effort "max" is not supported' --set appSettings.driverAi.effort=max
expect_fail "driverAi.enabled" 'appSettings.driverAi.enabled "yes" is not supported' --set-string appSettings.driverAi.enabled=yes
expect_fail "aiInsights.reservation.enabled" 'appSettings.aiInsights.reservation.enabled "1" is not supported' --set appSettings.aiInsights.reservation.enabled=1
for v in driverAi.maxCasesPerDriverPerDay=0 driverAi.maxCasesPerDriverPerDay=101 driverAi.feedbackTimeoutHours=0 \
  driverAi.feedbackTimeoutHours=169 ai.budget.driverDailyTokens=-1 ai.budget.driverDailyTokens=10000000001 \
  ai.rateLimit.driverPerMinute=0 ai.rateLimit.driverPerMinute=1001; do
  expect_fail "$v" "appSettings.${v%%=*} \"${v#*=}\" is not supported" --set "appSettings.$v"
done
for v in aiInsights.debounceSeconds=3601 aiInsights.cooldownMinutes=0 aiInsights.siteIncidentThreshold=1 \
  aiInsights.maxPerSitePerDay=10001 aiWorkers.stuckSessions.idleMinutes=14 \
  aiInsights.expireAfterDays=0 aiInsights.expireAfterDays=366 \
  aiWorkers.stuckSessions.offlineEndAfterHours=0 aiWorkers.stuckSessions.offlineEndAfterHours=721 \
  aiWorkers.stuckSessions.offlineEndAfterHours=1.5 \
  aiWorkers.proposalTtlHours=169 ai.mcp.rateLimitPerMinute=0 ai.mcp.dailyCallsPerKey=10000001 \
  ai.budget.companyMonthlyTokens=1000000000001 ai.budget.siteMonthlyTokens=-1 \
  ai.budget.siteDailyTokens=10000000001 ai.budget.warnPercent=0 ai.budget.warnPercent=1.5; do
  expect_fail "$v" "appSettings.${v%%=*} \"${v#*=}\" is not supported" --set "appSettings.$v"
done
for o in https://agent.example.com/ https://agent.example.com/path ftp://agent.example.com agent.example.com \
  'https://agent.example.com?x=1' https://; do
  expect_fail "origin $o" 'appSettings.ai.mcp.allowedOrigins entry' --set-json "appSettings.ai.mcp.allowedOrigins=[\"$o\"]"
done
expect_fail "origins not a list" 'appSettings.ai.mcp.allowedOrigins must be a list' --set appSettings.ai.mcp.allowedOrigins=https://agent.example.com
MANY=$(node -e 'console.log(JSON.stringify(Array.from({ length: 51 }, (_, i) => "https://a" + i + ".example.com")))')
expect_fail "51 origins" 'more than 50 entries' --set-json "appSettings.ai.mcp.allowedOrigins=$MANY"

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

# Report week start: empty keeps the dashboard value, monday or sunday render,
# another day fails.
if render "$TMP/week-default.json"; then
  if r=$(expect_json "$TMP/week-default.json" '{"company.weekStart":""}'); then ok; else bad "week start default: $r"; fi
else bad "week start default: $(head -1 "$TMP/render.err")"; fi
if render "$TMP/week-set.json" --set appSettings.company.weekStart=sunday; then
  if r=$(expect_json "$TMP/week-set.json" '{"company.weekStart":"sunday"}'); then ok; else bad "week start set: $r"; fi
else bad "week start set: $(head -1 "$TMP/render.err")"; fi
expect_fail "company.weekStart" 'appSettings.company.weekStart "friday" is not supported' --set appSettings.company.weekStart=friday

# Invoice payment information: empty keeps the dashboard value, the IBAN and
# BIC render normalized, an IBAN with a bad checksum, a BIC of another length,
# a holder over 70 characters and a non-boolean QR switch fail.
if render "$TMP/bank-default.json"; then
  if r=$(expect_json "$TMP/bank-default.json" '{"company.bankAccountHolder":"","company.iban":"","company.bic":"","company.bankName":"","invoice.epcQrEnabled":""}'); then ok; else bad "bank details default: $r"; fi
else
  bad "bank details default: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/bank-set.json" --set-string 'appSettings.company.iban=de89 3704 0044 0532 0130 00' --set appSettings.company.bic=cobadeffxxx --set-string 'appSettings.company.bankAccountHolder=Acme GmbH' --set appSettings.company.bankName=Commerzbank --set appSettings.invoice.epcQrEnabled=false; then
  if r=$(expect_json "$TMP/bank-set.json" '{"company.bankAccountHolder":"Acme GmbH","company.iban":"DE89370400440532013000","company.bic":"COBADEFFXXX","company.bankName":"Commerzbank","invoice.epcQrEnabled":false}'); then ok; else bad "bank details set: $r"; fi
else
  bad "bank details set: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/bank-gb.json" --set appSettings.company.iban=GB82WEST12345698765432 --set appSettings.invoice.epcQrEnabled=true; then
  if r=$(expect_json "$TMP/bank-gb.json" '{"company.iban":"GB82WEST12345698765432","invoice.epcQrEnabled":true}'); then ok; else bad "bank details GB: $r"; fi
else
  bad "bank details GB: render failed: $(head -1 "$TMP/render.err")"
fi
expect_fail "company.iban checksum" 'appSettings.company.iban "DE89370400440532013001" is not supported' --set appSettings.company.iban=DE89370400440532013001
expect_fail "company.iban format" 'appSettings.company.iban "DE89-3704" is not supported' --set appSettings.company.iban=DE89-3704
expect_fail "company.bic" 'appSettings.company.bic "COBADEF" is not supported' --set appSettings.company.bic=COBADEF
expect_fail "company.bankAccountHolder" 'appSettings.company.bankAccountHolder is not supported' --set "appSettings.company.bankAccountHolder=$(printf 'x%.0s' $(seq 71))"
expect_fail "invoice.epcQrEnabled" 'appSettings.invoice.epcQrEnabled "yes" is not supported' --set-string appSettings.invoice.epcQrEnabled=yes

# Invoice seller tax IDs: empty keeps the dashboard value, the VAT ID renders
# without spaces in upper case, the removed taxId and taxIdLabel keys fail
# (empty values from an older values file still render), a VAT ID without a
# country prefix or over 16 characters, a tax number over 32 characters and a
# label over 40 characters or with a line break fail.
if render "$TMP/seller-default.json"; then
  if r=$(expect_json "$TMP/seller-default.json" '{"company.vatId":"","company.vatIdLabel":"","company.taxNumber":"","company.taxNumberLabel":""}'); then ok; else bad "seller default: $r"; fi
  if node -e 'const g = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.exit("company.taxId" in g || "company.taxIdLabel" in g ? 1 : 0)' "$TMP/seller-default.json"; then ok; else bad "seller default: a removed key rendered"; fi
else
  bad "seller default: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/seller-set.json" --set-string 'appSettings.company.vatId= de 123 456 789 ' --set-string 'appSettings.company.taxNumber=12-3456789' --set-string 'appSettings.company.taxNumberLabel= EIN ' --set-string 'appSettings.company.vatIdLabel=USt-IdNr.'; then
  if r=$(expect_json "$TMP/seller-set.json" '{"company.vatId":"DE123456789","company.vatIdLabel":"USt-IdNr.","company.taxNumber":"12-3456789","company.taxNumberLabel":"EIN"}'); then ok; else bad "seller set: $r"; fi
else
  bad "seller set: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/seller-old-empty.json" --set-string appSettings.company.taxId= --set-string appSettings.company.taxIdLabel=; then ok; else bad "seller old keys empty: $(head -1 "$TMP/render.err")"; fi
expect_fail "company.taxId removed" 'appSettings.company.taxId was removed: set company.vatId or company.taxNumber' --set appSettings.company.taxId=DE123456789
expect_fail "company.taxIdLabel removed" 'appSettings.company.taxIdLabel was removed: set company.vatIdLabel or company.taxNumberLabel' --set appSettings.company.taxIdLabel=Steuernummer
expect_fail "company.vatId prefix" 'appSettings.company.vatId "123456789" is not supported' --set-string appSettings.company.vatId=123456789
expect_fail "company.vatId length" 'appSettings.company.vatId "DE123456789012345" is not supported' --set-string appSettings.company.vatId=DE123456789012345
expect_fail "company.taxNumber" 'appSettings.company.taxNumber is not supported' --set "appSettings.company.taxNumber=$(printf '1%.0s' $(seq 33))"
expect_fail "company.vatIdLabel length" 'appSettings.company.vatIdLabel is not supported' --set "appSettings.company.vatIdLabel=$(printf 'x%.0s' $(seq 41))"
expect_fail "company.taxNumberLabel control character" 'appSettings.company.taxNumberLabel is not supported' --set-string $'appSettings.company.taxNumberLabel=E\tIN'

# Invoice payment QR fallback and PDF attachment: empty keeps the dashboard
# value, plain text and an https URL render, another URL scheme, a value over
# 300 characters and a non-boolean switch fail.
if render "$TMP/invoice-new-default.json"; then
  if r=$(expect_json "$TMP/invoice-new-default.json" '{"invoice.paymentQrFallback":"","invoice.attachPdfToDriverEmail":""}'); then ok; else bad "invoice new default: $r"; fi
else
  bad "invoice new default: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/invoice-new-url.json" --set-string 'appSettings.invoice.paymentQrFallback=https://pay.example.com/i/{invoiceNumber}?amount={amount}&currency={currency}' --set appSettings.invoice.attachPdfToDriverEmail=true; then
  if r=$(expect_json "$TMP/invoice-new-url.json" '{"invoice.paymentQrFallback":"https://pay.example.com/i/{invoiceNumber}?amount={amount}&currency={currency}","invoice.attachPdfToDriverEmail":true}'); then ok; else bad "invoice new url: $r"; fi
else
  bad "invoice new url: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/invoice-new-text.json" --set-string 'appSettings.invoice.paymentQrFallback=Invoice {invoiceNumber} {amount} {currency}' --set appSettings.invoice.attachPdfToDriverEmail=false; then
  if r=$(expect_json "$TMP/invoice-new-text.json" '{"invoice.paymentQrFallback":"Invoice {invoiceNumber} {amount} {currency}","invoice.attachPdfToDriverEmail":false}'); then ok; else bad "invoice new text: $r"; fi
else
  bad "invoice new text: render failed: $(head -1 "$TMP/render.err")"
fi
expect_fail "paymentQrFallback http" 'appSettings.invoice.paymentQrFallback is not supported. Use plain text or an https:// URL' --set-string 'appSettings.invoice.paymentQrFallback=http://pay.example.com/{invoiceNumber}'
expect_fail "paymentQrFallback javascript" 'appSettings.invoice.paymentQrFallback is not supported. Use plain text or an https:// URL' --set-string 'appSettings.invoice.paymentQrFallback=javascript:alert(1)'
expect_fail "paymentQrFallback ftp" 'appSettings.invoice.paymentQrFallback is not supported. Use plain text or an https:// URL' --set-string 'appSettings.invoice.paymentQrFallback=ftp://example.com/{invoiceNumber}'
expect_fail "paymentQrFallback length" 'appSettings.invoice.paymentQrFallback is not supported. Use one line of at most 300 characters' --set "appSettings.invoice.paymentQrFallback=$(printf 'x%.0s' $(seq 301))"
expect_fail "attachPdfToDriverEmail" 'appSettings.invoice.attachPdfToDriverEmail "yes" is not supported' --set-string appSettings.invoice.attachPdfToDriverEmail=yes

# Charger plate colors: empty renders no key (the dashboard value stays), a
# color renders lowercase, anything but # and 6 hex digits fails.
if render "$TMP/charger-colors-default.json"; then
  if node -e 'const g = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.exit("company.chargerColorAc" in g || "company.chargerColorDc" in g ? 1 : 0)' "$TMP/charger-colors-default.json"; then ok; else bad "charger colors default: an empty color rendered a key"; fi
else
  bad "charger colors default: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/charger-colors-set.json" --set-string 'appSettings.company.chargerColorAc=#1F2937' --set-string 'appSettings.company.chargerColorDc=#0ea5e9'; then
  if r=$(expect_json "$TMP/charger-colors-set.json" '{"company.chargerColorAc":"#1f2937","company.chargerColorDc":"#0ea5e9"}'); then ok; else bad "charger colors set: $r"; fi
else
  bad "charger colors set: render failed: $(head -1 "$TMP/render.err")"
fi
expect_fail "company.chargerColorAc short" 'appSettings.company.chargerColorAc "#fff" is not supported' --set-string 'appSettings.company.chargerColorAc=#fff'
expect_fail "company.chargerColorDc no hash" 'appSettings.company.chargerColorDc "1f2937" is not supported' --set-string appSettings.company.chargerColorDc=1f2937
expect_fail "company.chargerColorAc not hex" 'appSettings.company.chargerColorAc "#12345g" is not supported' --set-string 'appSettings.company.chargerColorAc=#12345g'

# Driver defaults: empty renders no key (the dashboard value stays), a value
# renders as given, anything else fails.
if render "$TMP/driver-defaults-default.json"; then
  if node -e 'const g = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.exit("system.distanceUnit" in g || "system.driverLanguage" in g ? 1 : 0)' "$TMP/driver-defaults-default.json"; then ok; else bad "driver defaults default: an empty value rendered a key"; fi
else
  bad "driver defaults default: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/driver-defaults-set.json" --set appSettings.system.distanceUnit=km --set appSettings.system.driverLanguage=zh-TW; then
  if r=$(expect_json "$TMP/driver-defaults-set.json" '{"system.distanceUnit":"km","system.driverLanguage":"zh-TW"}'); then ok; else bad "driver defaults set: $r"; fi
else
  bad "driver defaults set: render failed: $(head -1 "$TMP/render.err")"
fi
expect_fail "system.distanceUnit" 'appSettings.system.distanceUnit "mi" is not supported' --set appSettings.system.distanceUnit=mi
expect_fail "system.driverLanguage" 'appSettings.system.driverLanguage "fr" is not supported' --set appSettings.system.driverLanguage=fr
expect_fail "system.driverLanguage ko" 'appSettings.system.driverLanguage "ko" is not supported' --set appSettings.system.driverLanguage=ko
expect_fail "stationMessage.language ko" 'appSettings.stationMessage.language "ko" is not supported' --set appSettings.stationMessage.language=ko

# Password policy and session lifetimes: empty keeps the dashboard value and
# the key is not rendered, a set value renders as a JSON number or boolean,
# a value out of range or of the wrong type fails.
SECURITY_KEYS='["security.password.minLength","security.password.requireUppercase","security.password.requireLowercase",
"security.password.requireNumber","security.password.requireSymbol","security.session.operatorAccessMinutes",
"security.session.operatorRefreshDays","security.session.driverAccessMinutes","security.session.driverRefreshDays"]'
if render "$TMP/security-default.json"; then
  if node -e '
    const got = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const present = JSON.parse(process.argv[2]).filter((k) => k in got);
    if (present.length) { console.log("rendered " + present.join(", ")); process.exit(1); }
  ' "$TMP/security-default.json" "$SECURITY_KEYS"; then ok; else bad "password and session default: keys rendered"; fi
else
  bad "password and session default: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/security-old.json" --set appSettings.security.password=null --set appSettings.security.session=null; then ok; else
  bad "password and session without the blocks: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/security-set.json" --set appSettings.security.password.minLength=14 \
  --set appSettings.security.password.requireUppercase=false --set appSettings.security.password.requireLowercase=true \
  --set appSettings.security.password.requireNumber=true --set appSettings.security.password.requireSymbol=true \
  --set appSettings.security.session.operatorAccessMinutes=15 --set appSettings.security.session.operatorRefreshDays=90 \
  --set appSettings.security.session.driverAccessMinutes=1440 --set appSettings.security.session.driverRefreshDays=365; then
  if r=$(expect_json "$TMP/security-set.json" '{"security.password.minLength":14,"security.password.requireUppercase":false,"security.password.requireLowercase":true,"security.password.requireNumber":true,"security.password.requireSymbol":true,"security.session.operatorAccessMinutes":15,"security.session.operatorRefreshDays":90,"security.session.driverAccessMinutes":1440,"security.session.driverRefreshDays":365}'); then ok; else bad "password and session set: $r"; fi
else
  bad "password and session set: render failed: $(head -1 "$TMP/render.err")"
fi
# A values file number (float64) and a quoted whole number both render as numbers.
printf 'appSettings:\n  security:\n    password:\n      minLength: 8\n    session:\n      operatorRefreshDays: "1"\n' > "$TMP/security-values.yaml"
if render "$TMP/security-file.json" -f "$TMP/security-values.yaml"; then
  if r=$(expect_json "$TMP/security-file.json" '{"security.password.minLength":8,"security.session.operatorRefreshDays":1}'); then ok; else bad "password and session values file: $r"; fi
else
  bad "password and session values file: render failed: $(head -1 "$TMP/render.err")"
fi
expect_fail "security.password.minLength low" 'appSettings.security.password.minLength "7" is not supported' --set appSettings.security.password.minLength=7
expect_fail "security.password.minLength high" 'appSettings.security.password.minLength "65" is not supported' --set appSettings.security.password.minLength=65
expect_fail "security.password.minLength fraction" 'appSettings.security.password.minLength "12.5" is not supported' --set appSettings.security.password.minLength=12.5
expect_fail "security.password.minLength boolean" 'appSettings.security.password.minLength "true" is not supported' --set appSettings.security.password.minLength=true
expect_fail "security.password.requireSymbol string" 'appSettings.security.password.requireSymbol "yes" is not supported' --set-string appSettings.security.password.requireSymbol=yes
expect_fail "security.password.requireNumber quoted" 'appSettings.security.password.requireNumber "true" is not supported' --set-string appSettings.security.password.requireNumber=true
expect_fail "security.session.operatorAccessMinutes" 'appSettings.security.session.operatorAccessMinutes "4" is not supported' --set appSettings.security.session.operatorAccessMinutes=4
expect_fail "security.session.operatorRefreshDays" 'appSettings.security.session.operatorRefreshDays "91" is not supported' --set appSettings.security.session.operatorRefreshDays=91
expect_fail "security.session.driverAccessMinutes" 'appSettings.security.session.driverAccessMinutes "1441" is not supported' --set appSettings.security.session.driverAccessMinutes=1441
expect_fail "security.session.driverRefreshDays" 'appSettings.security.session.driverRefreshDays "0" is not supported' --set appSettings.security.session.driverRefreshDays=0
expect_fail "security.session.driverRefreshDays word" 'appSettings.security.session.driverRefreshDays "month" is not supported' --set appSettings.security.session.driverRefreshDays=month

# Required MFA: empty keeps the dashboard value and the key is not rendered, a
# set value renders as a JSON string or array, an unsupported value fails.
if render "$TMP/mfa-default.json"; then
  if node -e '
    const got = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const present = ["security.mfa.required", "security.mfa.requiredRoles"].filter((k) => k in got);
    if (present.length) { console.log("rendered " + present.join(", ")); process.exit(1); }
  ' "$TMP/mfa-default.json"; then ok; else bad "required MFA default: keys rendered"; fi
else
  bad "required MFA default: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/mfa-old.json" --set appSettings.security.mfaRequired=null --set appSettings.security.mfaRequiredRoles=null; then ok; else
  bad "required MFA without the values: render failed: $(head -1 "$TMP/render.err")"
fi
for mode in off all; do
  if render "$TMP/mfa-$mode.json" --set appSettings.security.mfaRequired=$mode; then
    if r=$(expect_json "$TMP/mfa-$mode.json" "{\"security.mfa.required\":\"$mode\"}"); then ok; else bad "required MFA $mode: $r"; fi
  else
    bad "required MFA $mode: render failed: $(head -1 "$TMP/render.err")"
  fi
done
if render "$TMP/mfa-roles.json" --set appSettings.security.mfaRequired=roles --set 'appSettings.security.mfaRequiredRoles={Admin,Site Manager}'; then
  if r=$(expect_json "$TMP/mfa-roles.json" '{"security.mfa.required":"roles","security.mfa.requiredRoles":["Admin","Site Manager"]}'); then ok; else bad "required MFA roles: $r"; fi
else
  bad "required MFA roles: render failed: $(head -1 "$TMP/render.err")"
fi
printf 'appSettings:\n  security:\n    mfaRequired: roles\n    mfaRequiredRoles:\n      - Admin\n' > "$TMP/mfa-values.yaml"
if render "$TMP/mfa-file.json" -f "$TMP/mfa-values.yaml"; then
  if r=$(expect_json "$TMP/mfa-file.json" '{"security.mfa.required":"roles","security.mfa.requiredRoles":["Admin"]}'); then ok; else bad "required MFA values file: $r"; fi
else
  bad "required MFA values file: render failed: $(head -1 "$TMP/render.err")"
fi
expect_fail "security.mfaRequired unknown" 'appSettings.security.mfaRequired "some" is not supported' --set appSettings.security.mfaRequired=some
expect_fail "security.mfaRequired boolean" 'appSettings.security.mfaRequired "true" is not supported' --set appSettings.security.mfaRequired=true
expect_fail "security.mfaRequired roles without roles" 'appSettings.security.mfaRequired "roles" needs appSettings.security.mfaRequiredRoles' --set appSettings.security.mfaRequired=roles
printf 'appSettings:\n  security:\n    mfaRequired: off\n' > "$TMP/mfa-unquoted.yaml"
expect_fail "security.mfaRequired unquoted off" 'Quote the value, for example mfaRequired: "off"' -f "$TMP/mfa-unquoted.yaml"
printf 'appSettings:\n  security:\n    mfaRequired: "off"\n' > "$TMP/mfa-quoted.yaml"
if render "$TMP/mfa-quoted.json" -f "$TMP/mfa-quoted.yaml"; then
  if r=$(expect_json "$TMP/mfa-quoted.json" '{"security.mfa.required":"off"}'); then ok; else bad "required MFA quoted off: $r"; fi
else
  bad "required MFA quoted off: render failed: $(head -1 "$TMP/render.err")"
fi
# Required MFA without email and TOTP: refused only when both are set to false.
expect_fail "security.mfaRequired all without email and TOTP" 'appSettings.security.mfaRequired "all" needs appSettings.security.mfaEmailEnabled or mfaTotpEnabled' --set appSettings.security.mfaRequired=all --set appSettings.security.mfaEmailEnabled=false --set appSettings.security.mfaTotpEnabled=false
expect_fail "security.mfaRequired roles without email and TOTP" 'appSettings.security.mfaRequired "roles" needs appSettings.security.mfaEmailEnabled or mfaTotpEnabled' --set appSettings.security.mfaRequired=roles --set 'appSettings.security.mfaRequiredRoles={Admin}' --set appSettings.security.mfaEmailEnabled=false --set appSettings.security.mfaTotpEnabled=false
if render "$TMP/mfa-totp-only.json" --set appSettings.security.mfaRequired=all --set appSettings.security.mfaEmailEnabled=false; then ok; else
  bad "required MFA with TOTP only: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/mfa-email-empty.json" --set appSettings.security.mfaRequired=all --set appSettings.security.mfaEmailEnabled= --set appSettings.security.mfaTotpEnabled=false; then ok; else
  bad "required MFA with email left to the dashboard: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/mfa-off-no-methods.json" --set appSettings.security.mfaRequired=off --set appSettings.security.mfaEmailEnabled=false --set appSettings.security.mfaTotpEnabled=false; then ok; else
  bad "required MFA off without methods: render failed: $(head -1 "$TMP/render.err")"
fi
expect_fail "security.mfaRequiredRoles not a list" 'appSettings.security.mfaRequiredRoles must be a list of role names' --set appSettings.security.mfaRequiredRoles=Admin
expect_fail "security.mfaRequiredRoles empty entry" 'appSettings.security.mfaRequiredRoles entry "" is not a role name' --set 'appSettings.security.mfaRequiredRoles[0]='
expect_fail "security.mfaRequiredRoles number entry" 'appSettings.security.mfaRequiredRoles entry "7" is not a role name' --set 'appSettings.security.mfaRequiredRoles={Admin,7}'
expect_fail "security.mfaRequiredRoles duplicate" 'appSettings.security.mfaRequiredRoles lists a role more than once' --set 'appSettings.security.mfaRequiredRoles={Admin,Admin}'
# The dashboard caps: at most 50 roles, each at most 100 characters.
LONG_ROLE=$(printf 'r%.0s' $(seq 1 101))
expect_fail "security.mfaRequiredRoles entry over 100 characters" 'is longer than 100 characters' --set "appSettings.security.mfaRequiredRoles={Admin,$LONG_ROLE}"
if render "$TMP/mfa-role-100.json" --set "appSettings.security.mfaRequiredRoles={${LONG_ROLE:1}}"; then ok; else
  bad "security.mfaRequiredRoles entry of 100 characters: render failed: $(head -1 "$TMP/render.err")"
fi
ROLES_51=$(seq -f 'Role%g' 1 51 | paste -sd, -)
ROLES_50=$(seq -f 'Role%g' 1 50 | paste -sd, -)
expect_fail "security.mfaRequiredRoles over 50 roles" 'lists 51 roles; the dashboard accepts at most 50' --set "appSettings.security.mfaRequiredRoles={$ROLES_51}"
if render "$TMP/mfa-roles-50.json" --set "appSettings.security.mfaRequiredRoles={$ROLES_50}"; then ok; else
  bad "security.mfaRequiredRoles of 50 roles: render failed: $(head -1 "$TMP/render.err")"
fi

# Passkeys: empty keeps the dashboard value and the key is not rendered, true
# or false renders, anything else fails, and passkey sign-in needs passkeys.
if render "$TMP/passkey-default.json"; then
  if node -e '
    const got = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const present = ["security.mfa.webauthnEnabled", "security.mfa.passkeyLoginEnabled"].filter((k) => k in got);
    if (present.length) { console.log("rendered " + present.join(", ")); process.exit(1); }
  ' "$TMP/passkey-default.json"; then ok; else bad "passkey default: keys rendered"; fi
else
  bad "passkey default: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/passkey-old.json" --set appSettings.security.mfaWebauthnEnabled=null --set appSettings.security.mfaPasskeyLoginEnabled=null; then ok; else
  bad "passkeys without the values: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/passkey-on.json" --set appSettings.security.mfaWebauthnEnabled=true --set appSettings.security.mfaPasskeyLoginEnabled=true; then
  if r=$(expect_json "$TMP/passkey-on.json" '{"security.mfa.webauthnEnabled":true,"security.mfa.passkeyLoginEnabled":true}'); then ok; else bad "passkeys on: $r"; fi
else
  bad "passkeys on: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/passkey-off.json" --set appSettings.security.mfaWebauthnEnabled=false --set appSettings.security.mfaPasskeyLoginEnabled=false; then
  if r=$(expect_json "$TMP/passkey-off.json" '{"security.mfa.webauthnEnabled":false,"security.mfa.passkeyLoginEnabled":false}'); then ok; else bad "passkeys off: $r"; fi
else
  bad "passkeys off: render failed: $(head -1 "$TMP/render.err")"
fi
expect_fail "security.mfaWebauthnEnabled string" 'appSettings.security.mfaWebauthnEnabled "yes" is not supported' --set-string appSettings.security.mfaWebauthnEnabled=yes
expect_fail "security.mfaPasskeyLoginEnabled quoted" 'appSettings.security.mfaPasskeyLoginEnabled "true" is not supported' --set-string appSettings.security.mfaPasskeyLoginEnabled=true
expect_fail "security.mfaPasskeyLoginEnabled without passkeys" 'appSettings.security.mfaPasskeyLoginEnabled true needs appSettings.security.mfaWebauthnEnabled' --set appSettings.security.mfaPasskeyLoginEnabled=true --set appSettings.security.mfaWebauthnEnabled=false

# Required MFA for drivers: empty keeps the dashboard value, true or false renders,
# anything else fails, and true needs email or TOTP.
if render "$TMP/drivers-default.json"; then
  if node -e '
    const got = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    if ("security.mfa.requireDrivers" in got) process.exit(1);
  ' "$TMP/drivers-default.json"; then ok; else bad "mfaRequireDrivers default: rendered"; fi
else
  bad "mfaRequireDrivers default: render failed: $(head -1 "$TMP/render.err")"
fi
for v in true false; do
  if render "$TMP/drivers-$v.json" --set appSettings.security.mfaRequireDrivers=$v; then
    if r=$(expect_json "$TMP/drivers-$v.json" "{\"security.mfa.requireDrivers\":$v}"); then ok; else bad "mfaRequireDrivers $v: $r"; fi
  else
    bad "mfaRequireDrivers $v: render failed: $(head -1 "$TMP/render.err")"
  fi
done
expect_fail "security.mfaRequireDrivers string" 'appSettings.security.mfaRequireDrivers "yes" is not supported' --set-string appSettings.security.mfaRequireDrivers=yes
expect_fail "security.mfaRequireDrivers without email and TOTP" 'appSettings.security.mfaRequireDrivers true needs appSettings.security.mfaEmailEnabled or mfaTotpEnabled' --set appSettings.security.mfaRequireDrivers=true --set appSettings.security.mfaEmailEnabled=false --set appSettings.security.mfaTotpEnabled=false
if render "$TMP/drivers-totp.json" --set appSettings.security.mfaRequireDrivers=true --set appSettings.security.mfaEmailEnabled=false; then ok; else
  bad "mfaRequireDrivers with TOTP only: render failed: $(head -1 "$TMP/render.err")"
fi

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

# SIM provider and station signal settings (appSettings.sim): empty keeps the
# dashboard value and the key is not rendered, a set value renders as a JSON
# boolean, number, string (organization id) or list, anything else fails.
SIM_KEYS='["sim.hologram.enabled","sim.hologram.orgId","sim.hologram.apiKeyEnc","sim.1nce.enabled","sim.1nce.clientId",
"sim.1nce.clientSecretEnc","sim.sessions.retentionDays",
"sim.sessions.fetchDays","sim.stationSignal.enabled","sim.signal.alertBelowDbm","sim.ocpp16.signalKeys",
"sim.signal.goodDbm","sim.signal.fairDbm"]'
if render "$TMP/sim-default.json"; then
  if node -e '
    const got = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const present = JSON.parse(process.argv[2]).filter((k) => k in got);
    if (present.length) { console.log("rendered " + present.join(", ")); process.exit(1); }
  ' "$TMP/sim-default.json" "$SIM_KEYS"; then ok; else bad "sim default: keys rendered"; fi
else
  bad "sim default: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/sim-old.json" --set appSettings.sim=null; then ok; else
  bad "sim without the block: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/sim-set.json" --set appSettings.sim.hologramEnabled=true --set-string appSettings.sim.hologramOrgId=012345 \
  --set appSettings.sim.sessionsFetchDays=1 \
  --set appSettings.sim.stationSignalEnabled=false --set appSettings.sim.signalAlertBelowDbm=-110 \
  --set 'appSettings.sim.ocpp16SignalKeys={SignalStrength,Vendor.Rssi}' \
  --set appSettings.sim.signalGoodDbm=-40 --set appSettings.sim.signalFairDbm=-140; then
  if r=$(expect_json "$TMP/sim-set.json" '{"sim.hologram.enabled":true,"sim.hologram.orgId":"012345","sim.sessions.fetchDays":1,"sim.stationSignal.enabled":false,"sim.signal.alertBelowDbm":-110,"sim.ocpp16.signalKeys":["SignalStrength","Vendor.Rssi"],"sim.signal.goodDbm":-40,"sim.signal.fairDbm":-140}'); then ok; else bad "sim set: $r"; fi
else
  bad "sim set: render failed: $(head -1 "$TMP/render.err")"
fi
# A values file: an unquoted organization id and quoted whole numbers.
printf 'appSettings:\n  sim:\n    hologramOrgId: 98765\n    sessionsFetchDays: "7"\n    signalGoodDbm: -70\n' > "$TMP/sim-values.yaml"
if render "$TMP/sim-file.json" -f "$TMP/sim-values.yaml"; then
  if r=$(expect_json "$TMP/sim-file.json" '{"sim.hologram.orgId":"98765","sim.sessions.fetchDays":7,"sim.signal.goodDbm":-70}'); then ok; else bad "sim values file: $r"; fi
else
  bad "sim values file: render failed: $(head -1 "$TMP/render.err")"
fi
expect_fail "sim.hologramEnabled string" 'appSettings.sim.hologramEnabled "yes" is not supported' --set-string appSettings.sim.hologramEnabled=yes
# 1NCE: the switch and the client id render; the client secret is refused.
if render "$TMP/sim-1nce.json" --set appSettings.sim.oneNceEnabled=true --set-string 'appSettings.sim.oneNceClientId= client-1.A_b '; then
  if r=$(expect_json "$TMP/sim-1nce.json" '{"sim.1nce.enabled":true,"sim.1nce.clientId":"client-1.A_b"}'); then ok; else bad "sim 1nce set: $r"; fi
else
  bad "sim 1nce set: render failed: $(head -1 "$TMP/render.err")"
fi
expect_fail "sim.oneNceEnabled string" 'appSettings.sim.oneNceEnabled "yes" is not supported' --set-string appSettings.sim.oneNceEnabled=yes
expect_fail "sim.oneNceClientId colon" 'appSettings.sim.oneNceClientId "user:pass" is not supported' --set-string 'appSettings.sim.oneNceClientId=user:pass'
expect_fail "sim.oneNceClientId space" 'appSettings.sim.oneNceClientId "two words" is not supported' --set-string 'appSettings.sim.oneNceClientId=two words'
expect_fail "sim.oneNceClientId too long" 'appSettings.sim.oneNceClientId' --set-string "appSettings.sim.oneNceClientId=$(printf 'x%.0s' $(seq 1 129))"
expect_fail "sim.oneNceClientSecret" 'appSettings.sim.oneNceClientSecret is not supported' --set-string appSettings.sim.oneNceClientSecret=secret
expect_fail "sim.stationSignalEnabled quoted" 'appSettings.sim.stationSignalEnabled "true" is not supported' --set-string appSettings.sim.stationSignalEnabled=true
expect_fail "sim.hologramOrgId letters" 'appSettings.sim.hologramOrgId "org-12" is not supported' --set appSettings.sim.hologramOrgId=org-12
expect_fail "sim.hologramOrgId too long" 'appSettings.sim.hologramOrgId "1234567890123456" is not supported' --set-string appSettings.sim.hologramOrgId=1234567890123456
expect_fail "sim.sessionsFetchDays low" 'appSettings.sim.sessionsFetchDays "0" is not supported' --set appSettings.sim.sessionsFetchDays=0
expect_fail "sim.sessionsFetchDays high" 'appSettings.sim.sessionsFetchDays "32" is not supported' --set appSettings.sim.sessionsFetchDays=32
expect_fail "sim.sessionsFetchDays fraction" 'appSettings.sim.sessionsFetchDays "1.5" is not supported' --set appSettings.sim.sessionsFetchDays=1.5
expect_fail "sim.signalAlertBelowDbm low" 'appSettings.sim.signalAlertBelowDbm "-141" is not supported' --set appSettings.sim.signalAlertBelowDbm=-141
expect_fail "sim.signalAlertBelowDbm high" 'appSettings.sim.signalAlertBelowDbm "-39" is not supported' --set appSettings.sim.signalAlertBelowDbm=-39
expect_fail "sim.signalAlertBelowDbm positive" 'appSettings.sim.signalAlertBelowDbm "80" is not supported' --set appSettings.sim.signalAlertBelowDbm=80
expect_fail "sim.signalGoodDbm word" 'appSettings.sim.signalGoodDbm "good" is not supported' --set appSettings.sim.signalGoodDbm=good
expect_fail "sim.signalFairDbm high" 'appSettings.sim.signalFairDbm "-30" is not supported' --set appSettings.sim.signalFairDbm=-30
expect_fail "sim good not above fair" 'appSettings.sim.signalGoodDbm -85 must be above appSettings.sim.signalFairDbm -85' --set appSettings.sim.signalGoodDbm=-85 --set appSettings.sim.signalFairDbm=-85
expect_fail "sim good below fair" 'appSettings.sim.signalGoodDbm -90 must be above appSettings.sim.signalFairDbm -80' --set appSettings.sim.signalGoodDbm=-90 --set appSettings.sim.signalFairDbm=-80
expect_fail "sim.ocpp16SignalKeys not a list" 'appSettings.sim.ocpp16SignalKeys must be a list' --set appSettings.sim.ocpp16SignalKeys=SignalStrength
expect_fail "sim.ocpp16SignalKeys blank entry" 'appSettings.sim.ocpp16SignalKeys entry "" is not a configuration key name' --set 'appSettings.sim.ocpp16SignalKeys[0]='
expect_fail "sim.ocpp16SignalKeys number entry" 'appSettings.sim.ocpp16SignalKeys entry "7" is not a configuration key name' --set 'appSettings.sim.ocpp16SignalKeys={Rssi,7}'
expect_fail "sim.ocpp16SignalKeys long entry" 'is longer than 50 characters' --set "appSettings.sim.ocpp16SignalKeys[0]=$(printf 'K%.0s' $(seq 1 51))"
expect_fail "sim.ocpp16SignalKeys duplicate" 'appSettings.sim.ocpp16SignalKeys lists a key more than once' --set 'appSettings.sim.ocpp16SignalKeys={Rssi,Rssi}'
expect_fail "sim.ocpp16SignalKeys too many" 'appSettings.sim.ocpp16SignalKeys lists 21 keys' --set "appSettings.sim.ocpp16SignalKeys={$(seq -f 'K%g' 1 21 | paste -sd, -)}"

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

# Payment terminal settings (appSettings.paymentTerminals): empty keeps the
# dashboard value and the key is not rendered; the secrets are refused.
TERMINAL_KEYS='["paymentTerminals.idtech.enabled","paymentTerminals.idtech.environment","paymentTerminals.idtech.merchantId",
"paymentTerminals.idtech.apiKeyEnc","paymentTerminals.idtech.apiSecretEnc","paymentTerminals.idtech.webhookSecretEnc"]'
if render "$TMP/terminal-default.json"; then
  if node -e '
    const got = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const present = JSON.parse(process.argv[2]).filter((k) => k in got);
    if (present.length) { console.log("rendered " + present.join(", ")); process.exit(1); }
  ' "$TMP/terminal-default.json" "$TERMINAL_KEYS"; then ok; else bad "terminal default: keys rendered"; fi
else
  bad "terminal default: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/terminal-old.json" --set appSettings.paymentTerminals=null; then ok; else
  bad "terminal without the block: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/terminal-set.json" --set appSettings.paymentTerminals.idtechEnabled=true \
  --set appSettings.paymentTerminals.idtechEnvironment=production --set-string 'appSettings.paymentTerminals.idtechMerchantId= merchant_01-A '; then
  if r=$(expect_json "$TMP/terminal-set.json" '{"paymentTerminals.idtech.enabled":true,"paymentTerminals.idtech.environment":"production","paymentTerminals.idtech.merchantId":"merchant_01-A"}'); then ok; else bad "terminal set: $r"; fi
else
  bad "terminal set: render failed: $(head -1 "$TMP/render.err")"
fi
printf 'appSettings:\n  paymentTerminals:\n    idtechEnabled: false\n    idtechMerchantId: 123456\n' > "$TMP/terminal-values.yaml"
if render "$TMP/terminal-file.json" -f "$TMP/terminal-values.yaml"; then
  if r=$(expect_json "$TMP/terminal-file.json" '{"paymentTerminals.idtech.enabled":false,"paymentTerminals.idtech.merchantId":"123456"}'); then ok; else bad "terminal values file: $r"; fi
else
  bad "terminal values file: render failed: $(head -1 "$TMP/render.err")"
fi
expect_fail "paymentTerminals.idtechEnabled string" 'appSettings.paymentTerminals.idtechEnabled "yes" is not supported' --set-string appSettings.paymentTerminals.idtechEnabled=yes
expect_fail "paymentTerminals.idtechEnvironment" 'appSettings.paymentTerminals.idtechEnvironment "live" is not supported' --set appSettings.paymentTerminals.idtechEnvironment=live
expect_fail "paymentTerminals.idtechMerchantId space" 'appSettings.paymentTerminals.idtechMerchantId "two words" is not supported' --set-string 'appSettings.paymentTerminals.idtechMerchantId=two words'
expect_fail "paymentTerminals.idtechMerchantId too long" 'appSettings.paymentTerminals.idtechMerchantId' --set-string "appSettings.paymentTerminals.idtechMerchantId=$(printf 'm%.0s' $(seq 1 65))"
for name in idtechApiKey idtechApiSecret idtechWebhookSecret; do
  expect_fail "paymentTerminals.$name" "appSettings.paymentTerminals.$name is not supported" --set-string "appSettings.paymentTerminals.$name=secret"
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

# Station data plans: the Wi-Fi or wired defaults render, empty dc and cellular
# values do not (the dashboard value stays), set ones render as numbers or strings.
if render "$TMP/plan.json"; then
  if expect_json "$TMP/plan.json" '{"ocpp.heartbeatInterval":900,"ocpp.csmsPingInterval":120,"ocpp.meterValueInterval":60,"ocpp.clockAlignedInterval":900,"ocpp.sampledMeasurands":"Energy.Active.Import.Register,Power.Active.Import,Current.Import","ocpp.alignedMeasurands":"Energy.Active.Import.Register"}'; then ok; else bad "data plan defaults"; fi
  if node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));process.exit(Object.keys(s).some(k=>k.startsWith("ocpp.dc.")||k.startsWith("ocpp.cellular."))?1:0)' "$TMP/plan.json"; then ok; else bad "data plan: an empty dc or cellular value rendered"; fi
else
  bad "data plan defaults: render failed: $(head -1 "$TMP/render.err")"
fi
if render "$TMP/plan-set.json" --set appSettings.ocpp.cellular.clockAlignedInterval=0 \
  --set appSettings.ocpp.cellular.heartbeatInterval=3600 --set appSettings.ocpp.dc.meterValueInterval=30 \
  --set "appSettings.ocpp.cellular.dc.sampledMeasurands=Energy.Active.Import.Register\,SoC"; then
  if expect_json "$TMP/plan-set.json" '{"ocpp.cellular.clockAlignedInterval":0,"ocpp.cellular.heartbeatInterval":3600,"ocpp.dc.meterValueInterval":30,"ocpp.cellular.dc.sampledMeasurands":"Energy.Active.Import.Register,SoC"}'; then ok; else bad "data plan set values"; fi
else
  bad "data plan set values: render failed: $(head -1 "$TMP/render.err")"
fi
for v in ocpp.heartbeatInterval=29 ocpp.cellular.heartbeatInterval=86401 ocpp.csmsPingInterval=3601 \
  ocpp.meterValueInterval=4 ocpp.cellular.dc.meterValueInterval=3601 ocpp.clockAlignedInterval=59 \
  ocpp.cellular.clockAlignedInterval=1.5; do
  expect_fail "$v" "appSettings.${v%%=*} \"${v#*=}\" is not supported" --set "appSettings.$v"
done
expect_fail "ocpp.sampledMeasurands" 'appSettings.ocpp.sampledMeasurands "SoC, Voltage" is not supported' --set "appSettings.ocpp.sampledMeasurands=SoC\, Voltage"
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
# anything that is not scheme://host[:port] fails the render.
for app in csms portal; do
  if helm template t "$CHART" "${S[@]}" --show-only "templates/$app-nginx-configmap.yaml" \
    --set 'storage.imgSrc=https://s3.example.com  http://minio.internal:9000 https://*.example.net' > "$TMP/csp.yaml" 2> "$TMP/csp.err"; then
    n=$(grep -c "https://\*.amazonaws.com https://s3.example.com http://minio.internal:9000 https://\*.example.net" "$TMP/csp.yaml")
    if [ "$n" -eq 3 ]; then ok; else bad "storage.imgSrc $app: origins in $n locations, want 3"; fi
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

# Route-aware charging switch: empty by default renders no key (the dashboard value
# stays on every upgrade), true or false render the boolean, anything else fails.
fc_absent() {
  node -e 'const g = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.exit("fleetCharging.enabled" in g ? 1 : 0)' "$1"
}
if render "$TMP/fc.json"; then
  if fc_absent "$TMP/fc.json"; then ok; else bad "fleetCharging default: an empty value rendered a key"; fi
else bad "fleetCharging default: $(head -1 "$TMP/render.err")"; fi
if render "$TMP/fc.json" --set appSettings.fleetCharging.enabled=true; then
  if r=$(expect_json "$TMP/fc.json" '{"fleetCharging.enabled":true}'); then ok; else bad "fleetCharging true: $r"; fi
else bad "fleetCharging true: $(head -1 "$TMP/render.err")"; fi
if render "$TMP/fc.json" --set appSettings.fleetCharging.enabled=false; then
  if r=$(expect_json "$TMP/fc.json" '{"fleetCharging.enabled":false}'); then ok; else bad "fleetCharging false: $r"; fi
else bad "fleetCharging false: $(head -1 "$TMP/render.err")"; fi
if render "$TMP/fc.json" --set-string appSettings.fleetCharging.enabled=""; then
  if fc_absent "$TMP/fc.json"; then ok; else bad "fleetCharging empty: an empty value rendered a key"; fi
else bad "fleetCharging empty: $(head -1 "$TMP/render.err")"; fi
expect_fail "fleetCharging.enabled" 'appSettings.fleetCharging.enabled "yes" is not supported' --set-string appSettings.fleetCharging.enabled=yes

# Bus depot interface (VDV 463) switch: empty renders no key (the dashboard value stays),
# true or false render the boolean, anything else fails.
if render "$TMP/vdv.json"; then
  if node -e 'const g = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.exit("vdv463.enabled" in g ? 1 : 0)' "$TMP/vdv.json"; then ok; else bad "vdv463 default: an empty value rendered a key"; fi
else bad "vdv463 default: $(head -1 "$TMP/render.err")"; fi
if render "$TMP/vdv.json" --set appSettings.features.vdv463Enabled=true; then
  if r=$(expect_json "$TMP/vdv.json" '{"vdv463.enabled":true}'); then ok; else bad "vdv463 true: $r"; fi
else bad "vdv463 true: $(head -1 "$TMP/render.err")"; fi
if render "$TMP/vdv.json" --set appSettings.features.vdv463Enabled=false; then
  if r=$(expect_json "$TMP/vdv.json" '{"vdv463.enabled":false}'); then ok; else bad "vdv463 false: $r"; fi
else bad "vdv463 false: $(head -1 "$TMP/render.err")"; fi
expect_fail "vdv463Enabled" 'appSettings.features.vdv463Enabled "yes" is not supported' --set-string appSettings.features.vdv463Enabled=yes

# Station units switch: empty renders no key (the dashboard value stays),
# true or false render the boolean, anything else fails.
if render "$TMP/units.json"; then
  if node -e 'const g = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.exit("stationUnits.enabled" in g ? 1 : 0)' "$TMP/units.json"; then ok; else bad "stationUnits default: an empty value rendered a key"; fi
else bad "stationUnits default: $(head -1 "$TMP/render.err")"; fi
if render "$TMP/units.json" --set appSettings.features.stationUnitsEnabled=true; then
  if r=$(expect_json "$TMP/units.json" '{"stationUnits.enabled":true}'); then ok; else bad "stationUnits true: $r"; fi
else bad "stationUnits true: $(head -1 "$TMP/render.err")"; fi
if render "$TMP/units.json" --set appSettings.features.stationUnitsEnabled=false; then
  if r=$(expect_json "$TMP/units.json" '{"stationUnits.enabled":false}'); then ok; else bad "stationUnits false: $r"; fi
else bad "stationUnits false: $(head -1 "$TMP/render.err")"; fi
expect_fail "stationUnitsEnabled" 'appSettings.features.stationUnitsEnabled "yes" is not supported' --set-string appSettings.features.stationUnitsEnabled=yes

# Driver RFID self-service switch: empty renders no key (the dashboard value stays),
# true or false render the boolean, anything else fails.
if render "$TMP/rfid.json"; then
  if node -e 'const g = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.exit("portal.rfidSelfServiceEnabled" in g ? 1 : 0)' "$TMP/rfid.json"; then ok; else bad "rfidSelfService default: an empty value rendered a key"; fi
else bad "rfidSelfService default: $(head -1 "$TMP/render.err")"; fi
if render "$TMP/rfid.json" --set appSettings.portal.rfidSelfServiceEnabled=true; then
  if r=$(expect_json "$TMP/rfid.json" '{"portal.rfidSelfServiceEnabled":true}'); then ok; else bad "rfidSelfService true: $r"; fi
else bad "rfidSelfService true: $(head -1 "$TMP/render.err")"; fi
if render "$TMP/rfid.json" --set appSettings.portal.rfidSelfServiceEnabled=false; then
  if r=$(expect_json "$TMP/rfid.json" '{"portal.rfidSelfServiceEnabled":false}'); then ok; else bad "rfidSelfService false: $r"; fi
else bad "rfidSelfService false: $(head -1 "$TMP/render.err")"; fi
expect_fail "rfidSelfServiceEnabled" 'appSettings.portal.rfidSelfServiceEnabled "yes" is not supported' --set-string appSettings.portal.rfidSelfServiceEnabled=yes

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

echo "app settings render tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
