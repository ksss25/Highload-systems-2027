locals {
  prod         = var.environment == "prod"
  name         = "music-rec-${var.environment}"
  mdb_env      = local.prod ? "PRODUCTION" : "PRESTABLE"
  first_zone   = keys(var.zones)[0]
  topic_events = "music-rec.playback.v1"
  topic_mark   = "music-rec.replication-watermark.v1"
}

resource "yandex_vpc_network" "main" {
  name = local.name
}

resource "yandex_vpc_gateway" "nat" {
  name = "${local.name}-nat"
  shared_egress_gateway {}
}

resource "yandex_vpc_route_table" "private" {
  network_id = yandex_vpc_network.main.id
  name       = "${local.name}-egress"
  static_route {
    destination_prefix = "0.0.0.0/0"
    gateway_id         = yandex_vpc_gateway.nat.id
  }
}

resource "yandex_vpc_subnet" "zone" {
  for_each       = var.zones
  name           = "${local.name}-${each.key}"
  network_id     = yandex_vpc_network.main.id
  zone           = each.key
  v4_cidr_blocks = [each.value]
  route_table_id = yandex_vpc_route_table.private.id
}

resource "yandex_vpc_address" "ingress" {
  name = "${local.name}-ingress"
  external_ipv4_address {
    zone_id = local.first_zone
  }
}

resource "yandex_vpc_security_group" "kubernetes" {
  name       = "${local.name}-k8s"
  network_id = yandex_vpc_network.main.id

  ingress {
    description       = "Traffic among control plane, pods and worker nodes"
    protocol          = "ANY"
    predefined_target = "self_security_group"
  }
  ingress {
    description       = "Cloud load balancer probes"
    protocol          = "TCP"
    from_port         = 0
    to_port           = 65535
    predefined_target = "loadbalancer_healthchecks"
  }
  ingress {
    description    = "HTTPS NodePort of the ingress gateway"
    protocol       = "TCP"
    port           = 30443
    v4_cidr_blocks = ["0.0.0.0/0"]
  }
  ingress {
    description    = "Kubernetes API for deployment runners"
    protocol       = "TCP"
    port           = 443
    v4_cidr_blocks = [var.admin_cidr]
  }
  egress {
    protocol       = "ANY"
    v4_cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "yandex_vpc_security_group" "databases" {
  name       = "${local.name}-mdb"
  network_id = yandex_vpc_network.main.id

  ingress {
    protocol          = "ANY"
    predefined_target = "self_security_group"
  }
  ingress {
    description       = "PostgreSQL Odyssey TLS"
    protocol          = "TCP"
    port              = 6432
    security_group_id = yandex_vpc_security_group.kubernetes.id
  }
  ingress {
    description       = "Managed Kafka SASL over TLS"
    protocol          = "TCP"
    port              = 9091
    security_group_id = yandex_vpc_security_group.kubernetes.id
  }
  egress {
    protocol       = "ANY"
    v4_cidr_blocks = values(var.zones)
  }
}

resource "yandex_iam_service_account" "cluster" {
  name = "${local.name}-cluster"
}

resource "yandex_iam_service_account" "nodes" {
  name = "${local.name}-nodes"
}

resource "yandex_resourcemanager_folder_iam_member" "cluster" {
  for_each  = toset(["k8s.clusters.agent", "vpc.publicAdmin", "load-balancer.admin"])
  folder_id = var.folder_id
  role      = each.key
  member    = "serviceAccount:${yandex_iam_service_account.cluster.id}"
}

resource "yandex_resourcemanager_folder_iam_member" "pull" {
  folder_id = var.folder_id
  role      = "container-registry.images.puller"
  member    = "serviceAccount:${yandex_iam_service_account.nodes.id}"
}

resource "yandex_kubernetes_cluster" "music" {
  name                    = local.name
  network_id              = yandex_vpc_network.main.id
  service_account_id      = yandex_iam_service_account.cluster.id
  node_service_account_id = yandex_iam_service_account.nodes.id
  release_channel         = "REGULAR"

  master {
    version            = "1.32"
    public_ip          = true
    security_group_ids = [yandex_vpc_security_group.kubernetes.id]
    dynamic "zonal" {
      for_each = local.prod ? [] : [local.first_zone]
      content {
        zone      = zonal.value
        subnet_id = yandex_vpc_subnet.zone[zonal.value].id
      }
    }
    dynamic "regional" {
      for_each = local.prod ? [true] : []
      content {
        region = "ru-central1"
        dynamic "location" {
          for_each = yandex_vpc_subnet.zone
          content {
            zone      = location.key
            subnet_id = location.value.id
          }
        }
      }
    }
  }

  lifecycle {
    precondition {
      condition     = (local.prod && length(var.zones) == 3) || (!local.prod && length(var.zones) == 1)
      error_message = "Production uses three zones and development uses one."
    }
  }

  depends_on = [yandex_resourcemanager_folder_iam_member.cluster]
}

resource "yandex_kubernetes_node_group" "application" {
  for_each   = yandex_vpc_subnet.zone
  cluster_id = yandex_kubernetes_cluster.music.id
  name       = "${local.name}-${each.key}"
  version    = "1.32"

  instance_template {
    platform_id = "standard-v3"
    network_interface {
      nat                = false
      subnet_ids         = [each.value.id]
      security_group_ids = [yandex_vpc_security_group.kubernetes.id]
    }
    resources {
      cores         = var.node.cores
      memory        = var.node.memory
      core_fraction = 100
    }
    boot_disk {
      type = "network-ssd"
      size = var.node.disk_gib
    }
    container_runtime {
      type = "containerd"
    }
  }

  scale_policy {
    fixed_scale {
      size = var.node.per_zone
    }
  }

  allocation_policy {
    location {
      zone = each.key
    }
  }

  depends_on = [yandex_resourcemanager_folder_iam_member.pull]
}
