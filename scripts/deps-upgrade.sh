#!/usr/bin/env bash

set -euo pipefail

KIND_FORK=github.com/hjames9/kind

cd "$(dirname "$0")/.."

fork=$(GOFLAGS=-mod=mod go list -m -f '{{.Version}}' "$KIND_FORK@main")
echo "Pointing sigs.k8s.io/kind at $KIND_FORK@$fork"
go mod edit -replace "sigs.k8s.io/kind=$KIND_FORK@$fork"

# One pass: upgrade, then the holds
upgrade() {
  go get -u ./...

  # Hold k8s.io/* at the minor version Helm was built against: Helm implements
  # client-go interfaces, which gain methods in a new minor (v0.38's
  # DeleteWithResult), so a newer k8s.io release doesn't build until Helm does
  helm=$(go list -m -f '{{.Version}}' helm.sh/helm/v4)
  helm_k8s=$(go mod graph | awk -v m="helm.sh/helm/v4@$helm" '$1 == m && $2 ~ /^k8s.io\/client-go@/ { sub(/.*@/, "", $2); print $2 }')
  if [ -z "$helm_k8s" ]; then
    echo "error: can't find the k8s.io/client-go version helm.sh/helm/v4@$helm requires" >&2
    exit 1
  fi
  minor=${helm_k8s%.*}
  pins=()
  for m in $(go mod edit -json | jq -r '.Require[] | select(.Path | startswith("k8s.io/")) | select(.Version | test("^v0\\.[0-9]+\\.[0-9]+$")) | select(.Version | startswith("'"$minor"'.") | not) | .Path'); do
    v=$(GOFLAGS=-mod=mod go list -m -versions "$m" | tr ' ' '\n' | grep -E "^${minor//./\\.}\.[0-9]+$" | tail -1 || true)
    if [ -n "$v" ]; then
      pins+=("$m@$v")
    else
      # New in a later minor (k8s.io/apiextensions-api in v0.38): nothing on
      # $minor needs it, and go get would search its pre-releases otherwise
      go mod edit -droprequire "$m"
    fi
  done
  if [ ${#pins[@]} -gt 0 ]; then
    echo "Holding k8s.io/* at $minor (helm.sh/helm/v4 $helm is built against k8s.io/client-go $helm_k8s)"
    go get "${pins[@]}"
  fi

  apimachinery=$(go list -m -f '{{.Version}}' k8s.io/apimachinery)
  if go mod graph | grep -q "^k8s.io/apimachinery@$apimachinery sigs.k8s.io/structured-merge-diff/v6@"; then
    openapi=$(go mod graph | awk -v m="k8s.io/apimachinery@$apimachinery" '$1 == m && $2 ~ /^k8s.io\/kube-openapi@/ { sub(/.*@/, "", $2); print $2 }')
    if [ -z "$openapi" ]; then
      echo "error: can't find the k8s.io/kube-openapi version k8s.io/apimachinery@$apimachinery requires" >&2
      exit 1
    fi
    echo "Holding k8s.io/kube-openapi at $openapi (k8s.io/apimachinery $apimachinery uses structured-merge-diff v6)"
    go get "k8s.io/kube-openapi@$openapi"
  fi
}

# A dependency that first appears in a pass (a module an upgrade starts to
# require) comes in at the version that module asks for, not the latest, so
# pass again until go.mod stops changing
for pass in 1 2 3 4 5; do
  echo "Upgrading dependencies (pass $pass)..."
  before=$(cat go.mod)
  upgrade
  go mod tidy
  if [ "$(cat go.mod)" = "$before" ]; then
    break
  fi
  if [ "$pass" = 5 ]; then
    echo "error: go.mod still changing after $pass passes" >&2
    exit 1
  fi
done

go build ./...
