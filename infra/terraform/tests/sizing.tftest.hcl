mock_provider "yandex" {}

variables {
  postgres_password = "offline-test-postgres-password"
  kafka_password    = "offline-test-kafka-password"
}

run "topology" {
  command = plan

  assert {
    condition     = length(yandex_kubernetes_node_group.application) == (var.environment == "prod" ? 3 : 1)
    error_message = "The number of node groups must match the environment."
  }
  assert {
    condition = alltrue([
      for group in yandex_kubernetes_node_group.application :
      group.scale_policy[0].fixed_scale[0].size == (var.environment == "prod" ? 2 : 1)
    ])
    error_message = "Unexpected fixed node count."
  }
  assert {
    condition = alltrue([
      for _, cluster in yandex_mdb_kafka_cluster.journal :
      cluster.config[0].brokers_count == (var.environment == "prod" ? 3 : 1)
    ])
    error_message = "Kafka broker count does not match STORAGE."
  }
  assert {
    condition = alltrue([
      for _, topic in yandex_mdb_kafka_topic.playback :
      tonumber(topic.topic_config[0].min_insync_replicas) == (var.environment == "prod" ? 2 : 1)
    ])
    error_message = "Kafka min ISR must match the write acknowledgement policy."
  }
  assert {
    condition     = yandex_mdb_postgresql_cluster.music.config[0].resources[0].disk_size == (var.environment == "prod" ? 320 : 32)
    error_message = "PostgreSQL disk size does not match STORAGE."
  }
}
