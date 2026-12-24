#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
if [[ -n "${OPERATIONS_OUTPUT_DIR:-}" ]]; then
  mkdir -p "$OPERATIONS_OUTPUT_DIR"
  output=$(cd "$OPERATIONS_OUTPUT_DIR" && pwd)
else
  output=$(mktemp -d)
  trap 'rm -r -- "$output"' EXIT
fi
version=1.32.0
catalog='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
validate() {
  kubeconform -strict -summary -kubernetes-version "$version" -schema-location default -schema-location "$catalog" "$@"
}

TF_CLI_CONFIG_FILE="${TF_CLI_CONFIG_FILE:-$PWD/infra/terraform/terraform-mirror.tfrc}" \
  CHECK_OUTPUT_DIR="$output/platform" ./scripts/check-platform.sh

for env in dev prod; do
  edge="deploy/music-gateway/values-$env.yaml"
  helm lint deploy/music-gateway -f "$edge"
  helm template music-gateway deploy/music-gateway --namespace istio-ingress \
    --kube-version "$version" -f "$edge" >"$output/edge-$env.yaml"
  validate "$output/edge-$env.yaml"
done

kubectl kustomize monitoring >"$output/monitoring.yaml"
validate deploy/argocd/projects.yaml deploy/argocd/applications-dev.yaml deploy/argocd/applications-prod.yaml "$output/monitoring.yaml"

ruby -ryaml -e '
  rules = YAML.load_stream(File.read(ARGV.fetch(0))).compact.select { |obj| obj["kind"] == "PrometheusRule" }
  abort "Missing PrometheusRule" if rules.empty?
  puts YAML.dump({"groups" => rules.flat_map { |obj| obj.fetch("spec").fetch("groups") }})
' "$output/monitoring.yaml" >"$output/like-slo.rules.yaml"
cp monitoring/tests/like-slo.test.yaml "$output/like-slo.test.yaml"
promtool check rules "$output/like-slo.rules.yaml"
promtool test rules "$output/like-slo.test.yaml"
