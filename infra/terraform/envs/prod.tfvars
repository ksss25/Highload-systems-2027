environment = "prod"
folder_id   = "replace-with-prod-folder-id"
admin_cidr  = "192.0.2.20/32"
zones = {
  ru-central1-a = "10.31.0.0/24"
  ru-central1-b = "10.31.1.0/24"
  ru-central1-d = "10.31.2.0/24"
}
node     = { per_zone = 2, cores = 20, memory = 64, disk_gib = 128 }
postgres = { preset = "s3-c8-m32", disk_gib = 320 }
kafka    = { brokers = 3, partitions = 24, min_isr = 2, preset = "s3-c4-m16", disk_gib = 200 }
