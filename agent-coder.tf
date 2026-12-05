# ---------------------------------------------------------------
# 1. Service Account
# ---------------------------------------------------------------
# 1.1. Service Account 
# ---------------------------------------------------------------
resource "google_service_account" "agent_coder_service_account" {
  account_id = "agent-coder"
  display_name = "Agent Coder Service Account"
}
resource "google_service_account_key" "agent-coder-sa-key" {
    service_account_id = google_service_account.agent_coder_service_account.name
    private_key_type   = "TYPE_GOOGLE_CREDENTIALS_FILE"
}

# ---------------------------------------------------------------
# 1.2. Service Account Roles
# ---------------------------------------------------------------
resource "google_project_iam_member" "agent_coder_role_secretmanagedaccessor" {
    project = var.gcp_pid
    role = "roles/secretmanager.secretAccessor"
    member = format("serviceAccount:%s", google_service_account.agent_coder_service_account.email)
}
resource "google_project_iam_member" "agent_coder_role_gcs" {
    project = var.gcp_pid
    role = "roles/storage.admin"
    member = format("serviceAccount:%s", google_service_account.agent_coder_service_account.email)
}
resource "google_project_iam_member" "agent_coder_role_pubsub" {
    project = var.gcp_pid
    role = "roles/pubsub.publisher"
    member = format("serviceAccount:%s", google_service_account.agent_coder_service_account.email)
}

# ---------------------------------------------------------------
# 1.3. Variables and GCP Secrets
# ---------------------------------------------------------------
variable "coding_agent_ape_api_key" {
    description = "APE API Key to be used by Coding Agents"
    type = string
    sensitive = true
}
resource "google_secret_manager_secret" "secret_coding_agent_ape_api_key" {
    secret_id = "agent-coder-ape-api-key"
    replication {
      auto {}
    }
}
resource "google_secret_manager_secret_version" "secret_version_coding_agent_ape_api_key" {
    secret = google_secret_manager_secret.secret_coding_agent_ape_api_key.id
    secret_data = var.coding_agent_ape_api_key
}

# ---------------------------------------------------------------
# 1.4. GKE Workload Identity principal
# agent-coder runs on the GKE cluster (toto-terra-gke, other GCP project) as the Kubernetes
# ServiceAccount `agent-coder` in namespace agents-dev / agents-prod, using direct Workload Identity
# federation (no Google SA). Grants are scoped to the resources it needs, not project-wide.
# ---------------------------------------------------------------
locals {
    agent_coder_gke_principal = format(
        "principal://iam.googleapis.com/projects/%s/locations/global/workloadIdentityPools/%s.svc.id.goog/subject/ns/agents-%s/sa/agent-coder",
        var.gke_project_number,
        var.gke_project_id,
        var.toto_environment,
    )
}
resource "google_secret_manager_secret_iam_member" "agent_coder_gke_claude_token" {
    project = var.gcp_pid
    secret_id = google_secret_manager_secret.secret_claude_token.secret_id
    role = "roles/secretmanager.secretAccessor"
    member = local.agent_coder_gke_principal
}
resource "google_secret_manager_secret_iam_member" "agent_coder_gke_gh_token" {
    project = var.gcp_pid
    secret_id = google_secret_manager_secret.secret_coding_agent_gh_token.secret_id
    role = "roles/secretmanager.secretAccessor"
    member = local.agent_coder_gke_principal
}
resource "google_secret_manager_secret_iam_member" "agent_coder_ape_api_key" {
    project = var.gcp_pid
    secret_id = google_secret_manager_secret.secret_coding_agent_ape_api_key.secret_id
    role = "roles/secretmanager.secretAccessor"
    member = local.agent_coder_gke_principal
}
resource "google_storage_bucket_iam_member" "agent_coder_gke_agents_data" {
    bucket = google_storage_bucket.agents-data-bucket.name
    role = "roles/storage.objectAdmin"
    member = local.agent_coder_gke_principal
}

# --------------------------------------------------------------
# 2. Artifact Repository
# ---------------------------------------------------------------
resource "google_artifact_registry_repository" "agent_coder_registry" {
    location = var.gcp_region
    repository_id = "agent-coder"
    format = "DOCKER"
    description = "Agent Coder Artifact Registry"
    labels = {
        "created_by" = "terraform"
        "project" = var.gcp_pid
    }
}

# Allow the GKE nodes (toto-terra-gke, other GCP project) to pull images from this registry
resource "google_artifact_registry_repository_iam_member" "agent_coder_gke_reader" {
  project    = google_artifact_registry_repository.agent_coder_registry.project
  location   = google_artifact_registry_repository.agent_coder_registry.location
  repository = google_artifact_registry_repository.agent_coder_registry.name
  role       = "roles/artifactregistry.reader"
  member     = format("serviceAccount:gke-nodes@%s.iam.gserviceaccount.com", var.gke_project_id)
}

# ---------------------------------------------------------------
# 3. Github environment secrets & variables
# ---------------------------------------------------------------
resource "github_repository_environment" "agent_coder-github-environment" {
    repository = "agent-coder"
    environment = var.gcp_pid
}
resource "github_actions_environment_secret" "agent_coder-secret-cicdsakey" {
    repository = "agent-coder"
    environment = var.gcp_pid
    secret_name = "CICD_SERVICE_ACCOUNT"
    plaintext_value = jsonencode(jsondecode(base64decode(google_service_account_key.toto-cicd-sa-key.private_key)))
}
resource "github_actions_environment_variable" "agent_coder-var-gke-project-id" {
    repository = "agent-coder"
    environment = var.gcp_pid
    variable_name = "GKE_PROJECT_ID"
    value = var.gke_project_id
}
resource "github_actions_environment_variable" "agent_coder-var-gke-cluster-name" {
    repository = "agent-coder"
    environment = var.gcp_pid
    variable_name = "GKE_CLUSTER_NAME"
    value = var.gke_cluster_name
}
resource "github_actions_environment_variable" "agent_coder-var-gke-cluster-location" {
    repository = "agent-coder"
    environment = var.gcp_pid
    variable_name = "GKE_CLUSTER_LOCATION"
    value = var.gke_cluster_location
}
resource "github_actions_environment_variable" "agent_coder-var-ape-tasks-api-url" {
    repository = "agent-coder"
    environment = var.gcp_pid
    variable_name = "APE_TASKS_API_URL"
    value = format("https://api.%s.dr.nimat.dev/apetasks", var.toto_environment)
}
# ---------------------------------------------------------------
# 4. Task queue (Pub/Sub)
# agent-coder pulls its tasks from a pull subscription on the topic agentcodertasks (see pubsub.tf).
# KEDA (on the GKE cluster) scales agent-coder on the backlog of this subscription.
# No dead-letter topic for now: a message that keeps failing is redelivered (with backoff)
# until the 1-day retention expires.
# ---------------------------------------------------------------
resource "google_pubsub_subscription" "sub_agent_coder_tasks" {
    name = "agentcodertasks-sub"
    topic = google_pubsub_topic.topic_agent_coder_tasks.name

    ack_deadline_seconds = 600
    enable_exactly_once_delivery = true
    message_retention_duration = "86400s"

    expiration_policy {
      ttl = ""
    }

    retry_policy {
      minimum_backoff = "60s"
      maximum_backoff = "600s"
    }
}

# agent-coder (GKE Workload Identity principal) can pull from the subscription only
resource "google_pubsub_subscription_iam_member" "agent_coder_gke_tasks_subscriber" {
    project = var.gcp_pid
    subscription = google_pubsub_subscription.sub_agent_coder_tasks.name
    role = "roles/pubsub.subscriber"
    member = local.agent_coder_gke_principal
}

# ---------------------------------------------------------------
# 5. KEDA
# The KEDA operator (GKE cluster, Kubernetes SA keda-operator in namespace keda) reads the backlog
# of agentcodertasks-sub from Cloud Monitoring (gcp-pubsub scaler), so it needs monitoring.viewer
# on this project.
# ---------------------------------------------------------------
resource "google_project_iam_member" "keda_operator_monitoring_viewer" {
    project = var.gcp_pid
    role = "roles/monitoring.viewer"
    member = format(
        "principal://iam.googleapis.com/projects/%s/locations/global/workloadIdentityPools/%s.svc.id.goog/subject/ns/keda/sa/keda-operator",
        var.gke_project_number,
        var.gke_project_id,
    )
}
