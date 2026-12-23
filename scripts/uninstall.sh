#!/usr/bin/env bash
set -euo pipefail

RELEASE="evtivity"
NAMESPACE="evtivity"
# shellcheck source=SCRIPTDIR/lib.sh
source "$(dirname "$0")/lib.sh"

confirm="$(ask_yes_no "Uninstall '$RELEASE' (including PostgreSQL and Redis) from namespace '$NAMESPACE'?" n)"
if [ "$confirm" != "true" ]; then
  echo "Aborted."
  exit 1
fi

helm uninstall "$RELEASE" --namespace "$NAMESPACE" 2>/dev/null || echo "Release '$RELEASE' not found, skipping."
helm uninstall "${RELEASE}-postgresql" --namespace "$NAMESPACE" 2>/dev/null || echo "Release '${RELEASE}-postgresql' not found, skipping."
helm uninstall "${RELEASE}-redis" --namespace "$NAMESPACE" 2>/dev/null || echo "Release '${RELEASE}-redis' not found, skipping."

kubectl delete jobs -l app.kubernetes.io/component=migrate -n "$NAMESPACE" 2>/dev/null || true
# Created by install.sh, not by Helm.
kubectl delete secret "${RELEASE}-css-tls" "${RELEASE}-ocpp-tls" "${RELEASE}-redis-tls" -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
# The certificates that install.sh requested from cert-manager. A TLS Secret of the user stays.
kubectl delete certificates.cert-manager.io,secret -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=web-certificate" -n "$NAMESPACE" 2>/dev/null || true
# Created by the credential rotation hook, not by Helm, so uninstall keeps it.
kubectl delete secret "${RELEASE}-credentials" -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true

# The accounts of istio.mesh=ambient, which Helm keeps.
kubectl delete serviceaccount -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/part-of=evtivity-csms" -n "$NAMESPACE" 2>/dev/null || true

echo ""
echo "Uninstalled all releases from $NAMESPACE."
echo "Istio or Envoy Gateway stays, because other applications may use it. To remove an Istio that install.sh installed:"
echo "  for name in ztunnel istio-cni istiod istio-base; do helm uninstall \$name --namespace istio-system; done"

delete_pvcs="$(ask_yes_no "Delete persistent volume claims (all data will be lost)?" n)"
if [ "$delete_pvcs" = "true" ]; then
  kubectl delete pvc --all -n "$NAMESPACE" 2>/dev/null || echo "No PVCs found."
  echo "Deleted all PVCs from $NAMESPACE."
fi
