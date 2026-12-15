#!/usr/bin/env bash
set -euo pipefail

kube=(kubectl --context kind-quickapp-local -n quickapp-local)
if [[ -n $("${kube[@]}" get secret quickapp-db --ignore-not-found -o name) ]]; then
  exit 0
fi

password="Qa1$(openssl rand -hex 32)"
{
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: quickapp-db\nstringData:\n'
  printf '  sa-password: "%s"\n' "$password"
  printf '  connection-string: "Server=sqlserver,1433;Database=QuickApp;User ID=sa;Password=%s;Encrypt=True;TrustServerCertificate=True"\n' "$password"
} | "${kube[@]}" create -f -
