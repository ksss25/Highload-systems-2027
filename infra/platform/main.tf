locals {
  istio_repository = "oci://gcr.io/istio-release/charts"
  istio_version    = "1.27.3"
}

resource "helm_release" "base" {
  name             = "istio-base"
  namespace        = "istio-system"
  create_namespace = true
  repository       = local.istio_repository
  chart            = "base"
  version          = local.istio_version
  atomic           = true
}

resource "helm_release" "istiod" {
  name             = "istiod"
  namespace        = "istio-system"
  create_namespace = true
  repository       = local.istio_repository
  chart            = "istiod"
  version          = local.istio_version
  values           = [file("${path.module}/istiod-${var.environment}.yaml")]
  atomic           = true
  depends_on       = [helm_release.base]
}

resource "helm_release" "gateway" {
  name             = "istio-ingressgateway"
  namespace        = "istio-ingress"
  create_namespace = true
  repository       = local.istio_repository
  chart            = "gateway"
  version          = local.istio_version
  values = [
    file("${path.module}/gateway-${var.environment}.yaml"),
    yamlencode({ service = { loadBalancerIP = var.ingress_ip } }),
  ]
  atomic     = true
  depends_on = [helm_release.istiod]
}

resource "helm_release" "monitoring" {
  name             = "monitoring"
  namespace        = "monitoring"
  create_namespace = true
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = "75.15.0"
  values           = [file("${path.module}/${var.monitoring_values_file}")]
  atomic           = true
  timeout          = 600
}

resource "helm_release" "metrics_server" {
  name             = "metrics-server"
  namespace        = "kube-system"
  create_namespace = false
  repository       = "https://kubernetes-sigs.github.io/metrics-server"
  chart            = "metrics-server"
  version          = "3.12.2"
  values           = [file("${path.module}/metrics-server-${var.environment}.yaml")]
  atomic           = true
}
