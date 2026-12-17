
variable "project_id" {
  type        = string
  description = "GCP project ID: the Nyaya Setu project, or the customer's own project"
}

variable "deployment_ownership" {
  type        = string
  default     = "nyayasetu"
  description = "Who owns the target project: nyayasetu (managed) or customer (customer-owned GCP). Labels only; it never changes which project is used."

  validation {
    condition     = contains(["nyayasetu", "customer"], var.deployment_ownership)
    error_message = "deployment_ownership must be nyayasetu or customer."
  }
}

variable "impersonate_service_account" {
  type        = string
  default     = ""
  description = "Customer-owned deployments only: the customer service account Terraform runs as. Empty means the worker's own identity (Nyaya Setu managed GCP)."
  nullable    = false

  validation {
    condition     = var.impersonate_service_account == "" || can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]@[a-z][a-z0-9-]{4,28}[a-z0-9]\\.iam\\.gserviceaccount\\.com$", var.impersonate_service_account))
    error_message = "impersonate_service_account must be a service account email, or empty for a managed deployment."
  }
}

variable "worker_service_account_email" {
  type        = string
  description = "Identity granted access only to this firm's base.env secret. Managed: the Nyaya Setu worker. Customer-owned: the customer deployment service account."
}

variable "region" {
  type    = string
  default = "asia-south1"
}

variable "zone" {
  type    = string
  default = "asia-south1-a"
}

variable "firm_slug" {
  type        = string
  description = "Unique lowercase firm slug, e.g. demo-firm"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,30}[a-z0-9]$", var.firm_slug)) && !strcontains(var.firm_slug, "--")
    error_message = "firm_slug must be 3-32 lowercase letters/digits/dashes, start with a letter, end with a letter/digit, and not contain double dashes."
  }
}

variable "firm_name" {
  type    = string
  default = "Demo Firm"
}

variable "admin_email" {
  type        = string
  description = "Initial firm administrator email"
}

variable "admin_name" {
  type    = string
  default = "Firm Admin"
}

variable "machine_type" {
  type    = string
  default = "e2-standard-8"
}

variable "boot_disk_gb" {
  type    = number
  default = 100
}

variable "git_repo" {
  type    = string
  default = "https://github.com/Vamshi-SM/test-lisa.git"
}

variable "git_ref" {
  type        = string
  default     = "dev"
  description = "Branch or tag the firm VM clones at boot. Set a release tag for production; dev is the default so a test VM never points at a missing ref."

  validation {
    condition     = can(regex("^[A-Za-z0-9][A-Za-z0-9._/-]{0,99}$", var.git_ref)) && !strcontains(var.git_ref, "..")
    error_message = "git_ref must be a branch or tag name without spaces or '..'."
  }
}

variable "letsencrypt_email" {
  type        = string
  description = "Email for Let's Encrypt certificate registration"
}

variable "ssh_iap_only" {
  type        = bool
  default     = true
  description = "Allow SSH only through Google IAP TCP forwarding"
}

variable "create_firm_vm" {
  type        = bool
  default     = false
  description = "Worker-controlled second phase; only true after required Secret Manager versions are verified"
}

variable "license_seats" {
  type    = number
  default = 5
}

variable "license_expires_on" {
  type        = string
  default     = ""
  description = "License end date YYYY-MM-DD, or empty for no expiry"
}

variable "monthly_ai_budget_inr" {
  type    = number
  default = 0
}

variable "grant_vm_aiplatform_role" {
  type        = bool
  default     = true
  description = "Grant the firm VM's service account roles/aiplatform.user so the voice agent, transcription and Gemini models work through ADC. The deployment identity needs resourcemanager.projects.getIamPolicy and setIamPolicy for this binding."
}
