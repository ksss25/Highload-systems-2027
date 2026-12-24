output "cluster_id" {
  value = yandex_kubernetes_cluster.music.id
}
output "ingress_ipv4" {
  value = yandex_vpc_address.ingress.external_ipv4_address[0].address
}
output "postgres_primary" {
  value = "c-${yandex_mdb_postgresql_cluster.music.id}.rw.mdb.yandexcloud.net:6432"
}
output "kafka_bootstrap" {
  value = {
    for zone, cluster in yandex_mdb_kafka_cluster.journal :
    zone => [for broker in cluster.host : "${broker.name}:9091" if broker.role == "KAFKA"]
  }
}
