resource "yandex_mdb_postgresql_cluster" "music" {
  name                = "${local.name}-postgres"
  environment         = local.mdb_env
  network_id          = yandex_vpc_network.main.id
  security_group_ids  = [yandex_vpc_security_group.databases.id]
  deletion_protection = local.prod

  config {
    version = 16
    resources {
      resource_preset_id = var.postgres.preset
      disk_type_id       = "network-ssd"
      disk_size          = var.postgres.disk_gib
    }
    postgresql_config = {
      synchronous_commit = local.prod ? "SYNCHRONOUS_COMMIT_REMOTE_APPLY" : "SYNCHRONOUS_COMMIT_ON"
      max_connections    = local.prod ? 350 : 50
    }
    backup_retain_period_days = local.prod ? 7 : 1
    pooler_config {
      pooling_mode = "TRANSACTION"
    }
  }

  dynamic "host" {
    for_each = yandex_vpc_subnet.zone
    content {
      zone             = host.key
      subnet_id        = host.value.id
      assign_public_ip = false
    }
  }
}

resource "yandex_mdb_postgresql_user" "app" {
  cluster_id = yandex_mdb_postgresql_cluster.music.id
  name       = "music"
  password   = var.postgres_password
  conn_limit = local.prod ? 280 : 30
}

resource "yandex_mdb_postgresql_database" "music" {
  cluster_id = yandex_mdb_postgresql_cluster.music.id
  name       = "music"
  owner      = yandex_mdb_postgresql_user.app.name
}

resource "yandex_mdb_kafka_cluster" "journal" {
  for_each            = yandex_vpc_subnet.zone
  name                = "${local.name}-journal-${each.key}"
  environment         = local.mdb_env
  network_id          = yandex_vpc_network.main.id
  subnet_ids          = [each.value.id]
  security_group_ids  = [yandex_vpc_security_group.databases.id]
  deletion_protection = local.prod

  config {
    version          = "3.9"
    brokers_count    = var.kafka.brokers
    zones            = [each.key]
    assign_public_ip = false

    kafka {
      resources {
        resource_preset_id = var.kafka.preset
        disk_type_id       = "network-ssd"
        disk_size          = var.kafka.disk_gib
      }
    }
  }
}

resource "yandex_mdb_kafka_topic" "playback" {
  for_each           = yandex_mdb_kafka_cluster.journal
  cluster_id         = each.value.id
  name               = local.topic_events
  partitions         = var.kafka.partitions
  replication_factor = var.kafka.brokers
  topic_config {
    cleanup_policy      = "CLEANUP_POLICY_DELETE"
    retention_ms        = 604800000
    min_insync_replicas = var.kafka.min_isr
  }
}

resource "yandex_mdb_kafka_topic" "watermark" {
  for_each           = yandex_mdb_kafka_cluster.journal
  cluster_id         = each.value.id
  name               = local.topic_mark
  partitions         = 1
  replication_factor = var.kafka.brokers
  topic_config {
    cleanup_policy      = "CLEANUP_POLICY_COMPACT"
    min_insync_replicas = var.kafka.min_isr
  }
}

resource "yandex_mdb_kafka_user" "app" {
  for_each   = yandex_mdb_kafka_cluster.journal
  cluster_id = each.value.id
  name       = "music"
  password   = var.kafka_password
  dynamic "permission" {
    for_each = toset([
      "${yandex_mdb_kafka_topic.playback[each.key].name}:ACCESS_ROLE_PRODUCER",
      "${yandex_mdb_kafka_topic.playback[each.key].name}:ACCESS_ROLE_CONSUMER",
      "${yandex_mdb_kafka_topic.watermark[each.key].name}:ACCESS_ROLE_CONSUMER",
    ])
    content {
      topic_name = split(":", permission.value)[0]
      role       = split(":", permission.value)[1]
    }
  }
}

resource "yandex_mdb_kafka_user" "mirror" {
  for_each   = local.prod ? yandex_mdb_kafka_cluster.journal : {}
  cluster_id = each.value.id
  name       = "music-mirror"
  password   = var.kafka_password
  dynamic "permission" {
    for_each = toset([
      "${yandex_mdb_kafka_topic.playback[each.key].name}:ACCESS_ROLE_PRODUCER",
      "${yandex_mdb_kafka_topic.playback[each.key].name}:ACCESS_ROLE_CONSUMER",
      "${yandex_mdb_kafka_topic.watermark[each.key].name}:ACCESS_ROLE_PRODUCER",
    ])
    content {
      topic_name = split(":", permission.value)[0]
      role       = split(":", permission.value)[1]
    }
  }
}
