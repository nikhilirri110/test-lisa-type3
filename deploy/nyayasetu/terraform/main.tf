
provider "google" {
  project = var.project_id
  region  = var.region
  zone    = var.zone

  # Customer-owned GCP: Terraform acts as the customer's deployment service
  # account through short-lived impersonated credentials. The provider refreshes
  # them itself, so no token or key file ever passes through this configuration.
  # Managed GCP: null, which keeps using the worker's own attached identity.
  impersonate_service_account = var.impersonate_service_account != "" ? var.impersonate_service_account : null
}

locals {
  base_env_secret_name = "${var.firm_slug}-base-env"

  # Keep the service account ID within Google's length limit.
  vm_service_account_id = "ns-${substr(replace(var.firm_slug, "-", ""), 0, 20)}-vm"

  startup_script = templatefile("${path.module}/scripts/startup.sh.tftpl", {
    project_id             = var.project_id
    firm_slug_b64          = base64encode(var.firm_slug)
    firm_name_b64          = base64encode(var.firm_name)
    admin_email_b64        = base64encode(var.admin_email)
    admin_name_b64         = base64encode(var.admin_name)
    git_repo_b64           = base64encode(var.git_repo)
    git_ref_b64            = base64encode(var.git_ref)
    letsencrypt_email_b64  = base64encode(var.letsencrypt_email)
    license_seats          = var.license_seats
    license_expires_on_b64 = base64encode(var.license_expires_on)
    monthly_ai_budget_inr  = var.monthly_ai_budget_inr
    base_env_secret_name   = local.base_env_secret_name
  })
}

# Enable Secret Manager API.
resource "google_project_service" "secretmanager" {
  project            = var.project_id
  service            = "secretmanager.googleapis.com"
  disable_on_destroy = false
}

# Vertex AI serves the live voice agent, call transcription and any Gemini model
# the firm selects. It must be on before the first VM boots; a deployment needs
# only serviceusage.services.enable for this, and leaving the API on at destroy
# time keeps other firms in the same project working.
resource "google_project_service" "aiplatform" {
  project            = var.project_id
  service            = "aiplatform.googleapis.com"
  disable_on_destroy = false
}

# Create the firm's base.env secret container.
resource "google_secret_manager_secret" "base_env" {
  project   = var.project_id
  secret_id = local.base_env_secret_name

  replication {
    auto {}
  }

  depends_on = [google_project_service.secretmanager]
}

# Dedicated service account for this firm's VM.
resource "google_service_account" "firm_vm" {
  project      = var.project_id
  account_id   = local.vm_service_account_id
  display_name = "Nyaya Setu VM - ${var.firm_name}"
  description  = "Dedicated VM identity for firm ${var.firm_slug}"
}

# Allow the firm's VM to access only its own base.env secret.
resource "google_secret_manager_secret_iam_member" "base_env_access" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.base_env.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.firm_vm.email}"
}

# The VM's own identity calls Vertex AI with Application Default Credentials.
# roles/aiplatform.user is the narrowest predefined role that allows generateContent
# and the Live bidirectional session; nothing broader is granted to the VM.
resource "google_project_iam_member" "firm_vm_aiplatform" {
  count   = var.grant_vm_aiplatform_role ? 1 : 0
  project = var.project_id
  role    = "roles/aiplatform.user"
  member  = "serviceAccount:${google_service_account.firm_vm.email}"
}

# The worker can add and inspect versions only on this firm's base.env secret.
resource "google_secret_manager_secret_iam_member" "worker_base_env_adder" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.base_env.secret_id
  role      = "roles/secretmanager.secretVersionAdder"
  member    = "serviceAccount:${var.worker_service_account_email}"
}

resource "google_secret_manager_secret_iam_member" "worker_base_env_viewer" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.base_env.secret_id
  role      = "roles/secretmanager.viewer"
  member    = "serviceAccount:${var.worker_service_account_email}"
}

# Allow HTTP and HTTPS traffic.
resource "google_compute_firewall" "firm_web" {
  count   = var.create_firm_vm ? 1 : 0
  name    = "${var.firm_slug}-web"
  network = "default"
  project = var.project_id

  allow {
    protocol = "tcp"
    ports    = ["80", "443"]
  }

  source_ranges = ["0.0.0.0/0"]
  target_tags   = ["${var.firm_slug}-web"]
}

# Allow SSH through Google IAP when enabled.
resource "google_compute_firewall" "firm_ssh_iap" {
  count   = var.create_firm_vm && var.ssh_iap_only ? 1 : 0
  name    = "${var.firm_slug}-ssh-iap"
  network = "default"
  project = var.project_id

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }

  source_ranges = ["35.235.240.0/20"]
  target_tags   = ["${var.firm_slug}-web"]
}

# Dedicated VM for this firm.
resource "google_compute_instance" "firm" {
  count        = var.create_firm_vm ? 1 : 0
  name         = "ns-${var.firm_slug}"
  project      = var.project_id
  zone         = var.zone
  machine_type = var.machine_type
  tags         = ["${var.firm_slug}-web"]

  boot_disk {
    auto_delete = true

    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2204-lts"
      size  = var.boot_disk_gb
      type  = "pd-balanced"
    }
  }

  network_interface {
    network = "default"

    access_config {}
  }

  metadata_startup_script = local.startup_script

  service_account {
    email  = google_service_account.firm_vm.email
    scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  }

  labels = {
    application = "nyayasetu"
    firm        = replace(var.firm_slug, "-", "_")
    deployment  = "type3"
    ownership   = var.deployment_ownership
  }

  depends_on = [
    google_compute_firewall.firm_web,
    google_compute_firewall.firm_ssh_iap,
    google_secret_manager_secret_iam_member.base_env_access,
    google_project_iam_member.firm_vm_aiplatform,
    google_project_service.aiplatform
  ]
}
