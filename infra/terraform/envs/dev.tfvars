environment = "dev"
folder_id   = "replace-with-dev-folder-id"
admin_cidr  = "192.0.2.10/32"
zones       = { ru-central1-a = "10.21.0.0/24" }
node        = { per_zone = 1, cores = 8, memory = 16, disk_gib = 64 }
postgres    = { preset = "s3-c2-m8", disk_gib = 32 }
kafka       = { brokers = 1, partitions = 3, min_isr = 1, preset = "s3-c2-m8", disk_gib = 32 }
