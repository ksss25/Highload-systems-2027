#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
root=$PWD
scratch=$(mktemp -d)
trap 'if [[ -z "${CHECK_OUTPUT_DIR:-}" ]]; then rm -r -- "$scratch"; fi' EXIT
if [[ -n "${CHECK_OUTPUT_DIR:-}" ]]; then
  rmdir "$scratch"
  mkdir -p "$CHECK_OUTPUT_DIR"
  scratch=$(cd "$CHECK_OUTPUT_DIR" && pwd)
fi

# The release versions are the same as infra/platform/main.tf.
istio_version=1.27.3
stack_version=75.15.0
metrics_version=3.12.2
k8s=1.32.0
crd_catalog=https://raw.githubusercontent.com/datreeio/CRDs-catalog/main
schema_locations=(-schema-location default -schema-location "$crd_catalog/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json")
chart=deploy/music-platform
export TF_IN_AUTOMATION=1

helm version --short
terraform version
kubeconform -v
helm dependency build "$chart"
for env in dev prod; do
  values="$chart/values-$env.yaml"
  helm lint "$chart" -f "$values"
  helm template music "$chart" --namespace music --kube-version "$k8s" -f "$values" >"$scratch/app-$env.yaml"
  kubeconform -strict -summary -kubernetes-version "$k8s" "${schema_locations[@]}" "$scratch/app-$env.yaml"
done

for layer in terraform platform; do
  export TF_DATA_DIR="$scratch/tf-$layer"
  terraform -chdir="infra/$layer" fmt -check -recursive
  terraform -chdir="infra/$layer" init -backend=false -input=false
  terraform -chdir="infra/$layer" validate
  for env in dev prod; do
    terraform -chdir="infra/$layer" test -no-color -var-file="envs/$env.tfvars"
  done
done

istio_chart() {
  local chart_name=$1
  if [[ -n "${ISTIO_RELEASE_DIR:-}" ]]; then
    local chart_path=$chart_name
    if [[ "$chart_name" == istiod ]]; then
      chart_path=istio-control/istio-discovery
    fi
    printf '%s/manifests/charts/%s' "$ISTIO_RELEASE_DIR" "$chart_path"
  else
    printf 'oci://gcr.io/istio-release/charts/%s' "$chart_name"
  fi
}

render_istio() {
  local release=$1 chart_name=$2 namespace=$3
  shift 3
  helm template "$release" "$(istio_chart "$chart_name")" --version "$istio_version" \
    --namespace "$namespace" --kube-version "$k8s" "$@"
}

render_community() {
  local release=$1 chart_name=$2 repo=$3 version=$4 namespace=$5
  shift 5
  if [[ -n "${PLATFORM_CHART_CACHE:-}" ]]; then
    helm template "$release" "$PLATFORM_CHART_CACHE/$chart_name-$version.tgz" \
      --version "$version" --namespace "$namespace" --kube-version "$k8s" "$@"
  else
    helm template "$release" "$chart_name" --repo "$repo" \
      --version "$version" --namespace "$namespace" --kube-version "$k8s" "$@"
  fi
}

for env in dev prod; do
  platform="$root/infra/platform"
  ingress_ip=192.0.2.10
  if [[ "$env" == prod ]]; then ingress_ip=192.0.2.20; fi
  render_istio istio-base base istio-system --include-crds >"$scratch/base-$env.yaml"
  render_istio istiod istiod istio-system -f "$platform/istiod-$env.yaml" >"$scratch/istiod-$env.yaml"
  render_istio istio-ingressgateway gateway istio-ingress -f "$platform/gateway-$env.yaml" \
    --set-string "service.loadBalancerIP=$ingress_ip" >"$scratch/gateway-$env.yaml"

  render_community monitoring kube-prometheus-stack https://prometheus-community.github.io/helm-charts \
    "$stack_version" monitoring --include-crds -f "$platform/monitoring-values-$env.yaml" >"$scratch/monitoring-$env.yaml"
  render_community metrics-server metrics-server https://kubernetes-sigs.github.io/metrics-server \
    "$metrics_version" kube-system -f "$platform/metrics-server-$env.yaml" >"$scratch/metrics-$env.yaml"

  for crd in prometheuses servicemonitors podmonitors prometheusrules; do
    grep -Eq "^[[:space:]]*name: $crd\.monitoring\.coreos\.com" "$scratch/monitoring-$env.yaml"
  done
  grep -q '^kind: Prometheus$' "$scratch/monitoring-$env.yaml"
  grep -q 'app.kubernetes.io/name: kube-prometheus-stack-prometheus-operator' "$scratch/monitoring-$env.yaml" ||
    grep -q 'name: monitoring-kube-prometheus-operator' "$scratch/monitoring-$env.yaml"
  grep -q '^kind: Deployment$' "$scratch/istiod-$env.yaml"
  grep -q 'type: LoadBalancer' "$scratch/gateway-$env.yaml"
  grep -q 'nodePort: 30443' "$scratch/gateway-$env.yaml"
  echo "Platform charts rendered and required objects verified ($env)"
done
