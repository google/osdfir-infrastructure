/**
 * Copyright 2026 Google LLC
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
locals {
  # Direct WIF principal — no GSA or iam.gke.io/gcp-service-account annotation needed.
  grr_wif_principal = "principal://iam.googleapis.com/projects/${data.google_project.project.number}/locations/global/workloadIdentityPools/${var.project_id}.svc.id.goog/subject/ns/${var.grr_namespace}/sa/${var.grr_service_account}"

  # Map each secret to its generated password and authorized WIF principal(s).
  # If Fleetspeak is later split onto its own KSA (e.g., ns/grr/sa/fleetspeak-sa),
  # update the fleetspeak entry's member independently for per-secret least privilege.
  osdfir_db_secrets = {
    "osdfir-grr-db-password" = {
      value  = random_password.grr_db_password.result
      member = local.grr_wif_principal
    }
    "osdfir-fleetspeak-db-password" = {
      value  = random_password.fleetspeak_db_password.result
      member = local.grr_wif_principal
    }
  }
}

data "google_project" "project" {
  project_id  = var.project_id
}

##########################################################################
# Enable the required Cloud APIs
##########################################################################
resource "google_project_service" "artifactregistry" {
  project = var.project_id
  service = "artifactregistry.googleapis.com"

  disable_dependent_services = false
}

resource "google_project_service" "cloudbuild" {
  project = var.project_id
  service = "cloudbuild.googleapis.com"

  disable_dependent_services = false
}

resource "google_project_service" "cloudresourcemanager" {
  project = var.project_id
  service = "cloudresourcemanager.googleapis.com"

  disable_dependent_services = false
}

resource "google_project_service" "compute" {
  project = var.project_id
  service = "compute.googleapis.com"

  disable_dependent_services = false
}

resource "google_project_service" "monitoring" {
  project = var.project_id
  service = "monitoring.googleapis.com"

  disable_dependent_services = false
}

resource "google_project_service" "networksecurity" {
  project = var.project_id
  service = "networksecurity.googleapis.com"

  disable_dependent_services = false
}

resource "google_project_service" "pubsub" {
  project = var.project_id
  service = "pubsub.googleapis.com"

  disable_dependent_services = false
}

resource "google_project_service" "secretmanager" {
  project = var.project_id
  service = "secretmanager.googleapis.com"

  disable_dependent_services = false
}

resource "google_project_service" "servicenetworking" {
  project = var.project_id
  service = "servicenetworking.googleapis.com"

  disable_dependent_services = false
}

resource "google_project_service" "serviceusage" {
  project = var.project_id
  service = "serviceusage.googleapis.com"

  disable_dependent_services = false
}

resource "google_project_service" "sqladmin" {
  project = var.project_id
  service = "sqladmin.googleapis.com"

  disable_dependent_services = false
}

resource "google_project_service" "storage" {
  project = var.project_id
  service = "storage.googleapis.com"

  disable_dependent_services = false
}

##########################################################################
# Set up the GCS GRR Blobstore
##########################################################################
resource "google_storage_bucket" "grr_blobstore" {
  name                        = "blobstore-${var.project_id}"
  project                     = var.project_id
  location                    = var.region
  force_destroy               = true
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
}

resource "google_storage_bucket_iam_member" "grr_blobstore_admin" {
  bucket = google_storage_bucket.grr_blobstore.name
  role   = "roles/storage.admin"
  member = local.grr_wif_principal
  depends_on = [
    google_container_cluster.osdfir_cluster
  ]
}

##########################################################################
# Set up the VPC and subnet
##########################################################################
resource "google_compute_network" "vpc" {
  project                 = var.project_id
  name                    = "gke-vpc"
  auto_create_subnetworks = "false"
}

resource "google_compute_subnetwork" "subnet" {
  project       = var.project_id
  name          = "gke-subnet"
  ip_cidr_range = "10.0.0.0/16"
  region        = var.region
  network       = google_compute_network.vpc.id
  secondary_ip_range {
    range_name    = "services-range"
    ip_cidr_range = "10.1.0.0/16"
  }
  secondary_ip_range {
    range_name    = "pod-range"
    ip_cidr_range = "10.2.0.0/16"
  }
}

# allow access from health check ranges
resource "google_compute_firewall" "allow_l7_xlb_fw_hc" {
  project       = var.project_id
  name          = "allow-l7-xlb-fw-hc"
  direction     = "INGRESS"
  network       = google_compute_network.vpc.id
  source_ranges = ["130.211.0.0/22", "35.191.0.0/16"]
  allow {
    protocol = "tcp"
  }
  target_tags = ["allow-health-check"]
}

# allow ssh ingress from iap
resource "google_compute_firewall" "allow_ssh_ingress_from_iap" {
  project       = var.project_id
  name          = "allow-ssh-ingress-from-iap"
  direction     = "INGRESS"
  network       = google_compute_network.vpc.id
  source_ranges = ["35.235.240.0/20"]
  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

##########################################################################
# Set up the Internal Address for the Fleetspeak Frontend
##########################################################################
resource "google_compute_address" "fleetspeak_frontend_internal" {
  project      = var.project_id
  name         = "fleetspeak-frontend-internal"
  subnetwork   = google_compute_subnetwork.subnet.id
  address_type = "INTERNAL"
  region       = var.region
}

##########################################################################
# Set up the Cloud NAT
##########################################################################
resource "google_compute_router" "router" {
  project = var.project_id
  name    = "my-router"
  region  = google_compute_subnetwork.subnet.region
  network = google_compute_network.vpc.id

  bgp {
    asn = 64514
  }
}

resource "google_compute_router_nat" "nat" {
  project                            = var.project_id
  name                               = "my-router-nat"
  router                             = google_compute_router.router.name
  region                             = google_compute_router.router.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"

  log_config {
    enable = true
    filter = "ERRORS_ONLY"
  }
}

##########################################################################
# Set up the Artifact Registry 
##########################################################################
resource "google_artifact_registry_repository" "artifact_registry" {
  project       = var.project_id
  location      = var.region
  repository_id = "artifact-registry"
  description   = "docker repository"
  format        = "DOCKER"
}

resource "google_artifact_registry_repository_iam_member" "grr_artifact_writer" {
  project    = var.project_id
  location   = google_artifact_registry_repository.artifact_registry.location
  repository = google_artifact_registry_repository.artifact_registry.name
  role       = "roles/artifactregistry.writer"
  member     = local.grr_wif_principal
  depends_on = [
    google_container_cluster.osdfir_cluster
  ]
}

##########################################################################
# Set up the GKE cluster
##########################################################################
data "google_container_engine_versions" "gke_version" {
  project        = var.project_id
  location       = var.region
  version_prefix = "1.37."
}

resource "google_container_cluster" "osdfir_cluster" {
  project  = var.project_id
  name     = "osdfir-cluster"
  location = var.zone

  network    = google_compute_network.vpc.id
  subnetwork = google_compute_subnetwork.subnet.id

  ip_allocation_policy {
    cluster_secondary_range_name  = "pod-range"
    services_secondary_range_name = google_compute_subnetwork.subnet.secondary_ip_range.0.range_name
  }

  workload_identity_config {
    workload_pool = "${var.project_id}.svc.id.goog"
  }

  secret_manager_config {
    enabled = true
  }

  datapath_provider = "ADVANCED_DATAPATH"

  private_cluster_config {
    enable_private_nodes = true
  }

  addons_config {
    http_load_balancing {
      disabled = false
    }
  }

  gateway_api_config {
    channel = "CHANNEL_STANDARD"
  }

  enable_shielded_nodes = true

  monitoring_config {
    managed_prometheus {
      enabled = true
    }

    advanced_datapath_observability_config {
      enable_metrics = true
      enable_relay   = true
    }
  }

  deletion_protection = false
}

# Node Pool for GRR / Fleetspeak server nodes
resource "google_container_node_pool" "grr-node-pool" {
  project    = var.project_id
  name       = "grr-node-pool"
  location   = var.zone
  cluster    = google_container_cluster.osdfir_cluster.name
  
  version = data.google_container_engine_versions.gke_version.release_channel_default_version["REGULAR"]
  node_count = var.grr_pool_num_nodes

  node_config {
    oauth_scopes = [
      "https://www.googleapis.com/auth/devstorage.read_only",
      "https://www.googleapis.com/auth/logging.write",
      "https://www.googleapis.com/auth/monitoring",
    ]

    labels = {
      env      = var.project_id
      nodepool = var.nodepool
    }

    machine_type = var.nodepool_machine_type
    tags         = ["grr-pool-node", "allow-health-check"]
    metadata = {
      disable-legacy-endpoints = "true"
    }

    shielded_instance_config {
      enable_secure_boot = true
    }
  }
}

##########################################################################
# Set up the PubSub Topic and Subscriber for GRR Fleetspeak Service 
##########################################################################
resource "google_pubsub_topic" "grr_fleetspeak_service_topic" {
  project = var.project_id
  name    = "grr-fleetspeak-service-topic"

  message_storage_policy {
    allowed_persistence_regions = [
      var.region,
    ]
  }
}

resource "google_pubsub_subscription" "grr_fleetspeak_service_subscription" {
  project = var.project_id
  name    = "grr-fleetspeak-service-subscription"
  topic   = google_pubsub_topic.grr_fleetspeak_service_topic.id
}

resource "google_pubsub_topic_iam_member" "grr_fleetspeak_topic" {
  project    = var.project_id
  topic      = google_pubsub_topic.grr_fleetspeak_service_topic.name
  role       = "roles/pubsub.publisher"
  member     = local.grr_wif_principal
  depends_on = [
    google_container_cluster.osdfir_cluster
  ]
}

resource "google_pubsub_subscription_iam_member" "grr_fleetspeak_subscriber" {
  project      = var.project_id
  subscription = google_pubsub_subscription.grr_fleetspeak_service_subscription.name
  role         = "roles/pubsub.subscriber"
  member       = local.grr_wif_principal
  depends_on   = [
    google_container_cluster.osdfir_cluster
  ]
}

##########################################################################
# Set up the Cloud SQL database 
##########################################################################
resource "google_compute_global_address" "private_ip_address" {
  provider = google-beta
  project  = var.project_id

  name          = "private-ip-address"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  prefix_length = 16
  network       = google_compute_network.vpc.id
}

resource "google_service_networking_connection" "private_vpc_connection" {
  provider = google-beta

  network                 = google_compute_network.vpc.id
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.private_ip_address.name]
}

resource "random_id" "db_name_suffix" {
  byte_length = 4
}

resource "google_sql_database_instance" "instance" {
  provider = google-beta
  project  = var.project_id

  name             = "grr-fleetspeak-db"
  region           = var.region
  database_version = "MYSQL_8_0"

  depends_on = [google_service_networking_connection.private_vpc_connection]

  settings {
    tier = var.db_tier
    ip_configuration {
      ipv4_enabled                                  = false
      private_network                               = google_compute_network.vpc.id
      enable_private_path_for_google_cloud_services = true
    }
    database_flags {
      name  = "max_allowed_packet"
      value = "41943040"
    }
  }
}

resource "google_sql_database" "grr_database" {
  project  = var.project_id
  name     = "grr"
  instance = google_sql_database_instance.instance.name
}

resource "google_sql_database" "fleetspeak_database" {
  project  = var.project_id
  name     = "fleetspeak"
  instance = google_sql_database_instance.instance.name
}

resource "random_password" "grr_db_password" {
  length  = 24
  special = false
}

resource "random_password" "fleetspeak_db_password" {
  length  = 24
  special = false
}

resource "google_sql_user" "grr_user" {
  project  = var.project_id
  name     = "grr-user"
  instance = google_sql_database_instance.instance.name
  host     = "%"
  password = random_password.grr_db_password.result
}

resource "google_sql_user" "fleetspeak_user" {
  project  = var.project_id
  name     = "fleetspeak-user"
  instance = google_sql_database_instance.instance.name
  host     = "%"
  password = random_password.fleetspeak_db_password.result
}

##########################################################################
# Set up the Secrets Management
##########################################################################
resource "google_secret_manager_secret" "db_secrets" {
  for_each  = local.osdfir_db_secrets
  project   = var.project_id
  secret_id = each.key

  replication {
    # Note: If pinning hashicorp/google < 5.0, replace `auto {}` with `automatic = true`.
    auto {}
  }

  depends_on = [google_project_service.secretmanager]
}

resource "google_secret_manager_secret_version" "db_secrets" {
  for_each    = local.osdfir_db_secrets
  secret      = google_secret_manager_secret.db_secrets[each.key].id
  secret_data = each.value.value
}

# Secret-scoped least-privilege IAM binding (never project-wide).
resource "google_secret_manager_secret_iam_member" "db_secret_accessor" {
  for_each  = local.osdfir_db_secrets
  project   = var.project_id
  secret_id = google_secret_manager_secret.db_secrets[each.key].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = each.value.member

  depends_on = [google_container_cluster.osdfir_cluster]
}
