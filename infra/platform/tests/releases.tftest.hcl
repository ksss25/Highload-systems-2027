mock_provider "helm" {}

run "components" {
  command = plan

  assert {
    condition     = helm_release.base.chart == "base" && helm_release.istiod.chart == "istiod" && helm_release.gateway.chart == "gateway"
    error_message = "One of the three Istio releases is missing."
  }
  assert {
    condition     = helm_release.monitoring.chart == "kube-prometheus-stack" && helm_release.metrics_server.chart == "metrics-server"
    error_message = "Monitoring and the CPU metrics provider are required."
  }
  assert {
    condition     = yamldecode(helm_release.monitoring.values[0]).prometheus.prometheusSpec.replicas == (var.environment == "prod" ? 2 : 1)
    error_message = "Monitoring values do not match the environment."
  }
}
