#!/usr/bin/env bash
# The chart package (helm package, .helmignore) against this checkout: it renders the same manifests
# with every feature on, holds the install scripts, and carries no development file.
set -euo pipefail
cd "$(dirname "$0")/.."
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

helm package . --destination "$TMP" > /dev/null
tar xzf "$TMP"/evtivity-csms-*.tgz -C "$TMP"
PACKAGE="$TMP/evtivity-csms"

KEY=placeholderplaceholderplaceholder12
VALUES=(
  --set secrets.databaseUrl=postgres://u:p@db:5432/evtivity
  --set "secrets.jwtSecret=$KEY" --set "secrets.settingsEncryptionKey=$KEY"
  --set initialAdmin.password=PlaceholderPassw0rd!
  --set monitoring.enabled=true --set monitoring.loki.enabled=true --set monitoring.alloy.enabled=true
  --set monitoring.grafana.adminPassword=PlaceholderPassw0rd!
  --set credentialRotation.enabled=true
  --set credentialRotation.database.admin.passwordSecret.name=pg
  --set credentialRotation.redis.admin.passwordSecret.name=redis
  --set credentialRotation.redis.aclFile.name=acl
)
for user in api ocpp ocpi worker css; do
  VALUES+=(--set "secrets.redisUrls.$user=redis://$user:p@r:6379" --set "$user.enabled=true")
done
# The encryption and the network policies exclude each other, so each renders on its own.
for option in istio.enabled=false istio.enabled=true,istio.mesh=ambient networkPolicy.enabled=true; do
  helm template evtivity . "${VALUES[@]}" --set "$option" > "$TMP/checkout.yaml"
  helm template evtivity "$PACKAGE" "${VALUES[@]}" --set "$option" > "$TMP/package.yaml"
  cmp "$TMP/checkout.yaml" "$TMP/package.yaml"
done

for file in scripts/install.sh scripts/uninstall.sh scripts/lib.sh scripts/domain.sh redis/acl-rules.conf README.md LICENSE.md; do
  [ -f "$PACKAGE/$file" ] || { echo "missing in the package: $file"; exit 1; }
done
for file in node_modules test .github .husky package.json scripts/render-checks.mjs; do
  [ ! -e "$PACKAGE/$file" ] || { echo "development file in the package: $file"; exit 1; }
done
echo "chart package: ok"
