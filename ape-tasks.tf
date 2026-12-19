# ###############################################################
# ###############################################################
# ape-tasks
#
# Microservice hosted on the external GKE cluster (toto-terra-gke) and on Cloud Run.
# Built from the template gke-external/terraform/toto-ms-xxx.toto-terra.tf of the ape-tasks repo.
# Applied once per environment (totoexperiments = dev, totolive = prod).
#
# ape-tasks uses the Mongo database "apetasks": section 2.1 holds its Mongo credentials secrets.
# ###############################################################
# ###############################################################

# ---------------------------------------------------------------
# 1. Artifact Repository
# ---------------------------------------------------------------
resource "google_artifact_registry_repository" "ape-tasks-registry" {
    location = var.gcp_region
    repository_id = "ape-tasks"
    format = "DOCKER"
    description = "Ape Tasks Artifact Registry"
    labels = {
        "created_by" = "terraform"
        "project" = var.gcp_pid
    }

    cleanup_policy_dry_run = false
    cleanup_policies {
        id     = "keep-minimum-versions"
        action = "KEEP"
        most_recent_versions {
            keep_count            = 1
        }
    }
}

# The GKE nodes (service account gke-nodes of the GKE project) pull the images of this repository
resource "google_artifact_registry_repository_iam_member" "ape-tasks-registry-gke-reader" {
    project = google_artifact_registry_repository.ape-tasks-registry.project
    location = google_artifact_registry_repository.ape-tasks-registry.location
    repository = google_artifact_registry_repository.ape-tasks-registry.name
    role = "roles/artifactregistry.reader"
    member = format("serviceAccount:gke-nodes@%s.iam.gserviceaccount.com", var.gke_project_id)
}

# ---------------------------------------------------------------
# 2. Github environment secrets & variables (used by the release-*.yml workflows)
# ---------------------------------------------------------------
resource "github_repository_environment" "ape-tasks-github-environment" {
    repository = "ape-tasks"
    environment = var.gcp_pid
}
resource "github_actions_environment_secret" "ape-tasks-secret-cicdsakey" {
    repository = "ape-tasks"
    environment = var.gcp_pid
    secret_name = "CICD_SERVICE_ACCOUNT"
    plaintext_value = jsonencode(jsondecode(base64decode(google_service_account_key.toto-cicd-sa-key.private_key)))
}
resource "github_actions_environment_variable" "ape-tasks-var-pid" {
    repository = "ape-tasks"
    environment = var.gcp_pid
    variable_name = "GCP_PID"
    value = var.gcp_pid
}
# The GKE cluster the pipeline deploys to (kubectl set image), and the namespace of this environment (dev or prod)
resource "github_actions_environment_variable" "ape-tasks-var-gke-project-id" {
    repository = "ape-tasks"
    environment = var.gcp_pid
    variable_name = "GKE_PROJECT_ID"
    value = var.gke_project_id
}
resource "github_actions_environment_variable" "ape-tasks-var-gke-cluster-name" {
    repository = "ape-tasks"
    environment = var.gcp_pid
    variable_name = "GKE_CLUSTER_NAME"
    value = var.gke_cluster_name
}
resource "github_actions_environment_variable" "ape-tasks-var-gke-cluster-location" {
    repository = "ape-tasks"
    environment = var.gcp_pid
    variable_name = "GKE_CLUSTER_LOCATION"
    value = var.gke_cluster_location
}
resource "github_actions_environment_variable" "ape-tasks-var-gke-namespace" {
    repository = "ape-tasks"
    environment = var.gcp_pid
    variable_name = "GKE_NAMESPACE"
    value = var.toto_environment
}

# 2.1. Mongo credentials (database "apetasks")
variable "ape_tasks_mongo_user" {
    description = "Mongo User for ape-tasks (database apetasks)"
    type = string
    sensitive = true
}
variable "ape_tasks_mongo_pswd" {
    description = "Mongo Password for ape-tasks (database apetasks)"
    type = string
    sensitive = true
}
resource "google_secret_manager_secret" "ape-tasks-mongo-user" {
    secret_id = "ape-tasks-mongo-user"
    replication {
        auto { }
    }
}
resource "google_secret_manager_secret_version" "ape-tasks-mongo-user-version" {
    secret = google_secret_manager_secret.ape-tasks-mongo-user.id
    secret_data = var.ape_tasks_mongo_user
}
resource "google_secret_manager_secret" "ape-tasks-mongo-pswd" {
    secret_id = "ape-tasks-mongo-pswd"
    replication {
        auto { }
    }
}
resource "google_secret_manager_secret_version" "ape-tasks-mongo-pswd-version" {
    secret = google_secret_manager_secret.ape-tasks-mongo-pswd.id
    secret_data = var.ape_tasks_mongo_pswd
}

# 2.2. Valkey (Redis) password, for the agent reasoning stream (feature F03 of ape-tasks).
# Read by ape-tasks at startup, and by toto-terra-gke (Terraform data source) to configure Valkey's requirepass.
variable "ape_tasks_redis_pswd" {
    description = "Password of the Valkey (Redis) instance used by ape-tasks for the agent reasoning stream"
    type = string
    sensitive = true
}
resource "google_secret_manager_secret" "ape-tasks-redis-password" {
    secret_id = "ape-tasks-redis-password"
    replication {
        auto { }
    }
}
resource "google_secret_manager_secret_version" "ape-tasks-redis-password-version" {
    secret = google_secret_manager_secret.ape-tasks-redis-password.id
    secret_data = var.ape_tasks_redis_pswd
}
# The Terraform identity of toto-terra-gke (service account of the "terra" VM in the GKE project) reads
# this secret only (not project-wide) to configure Valkey.
resource "google_secret_manager_secret_iam_member" "ape-tasks-redis-password-gke-terraform-accessor" {
    project = google_secret_manager_secret.ape-tasks-redis-password.project
    secret_id = google_secret_manager_secret.ape-tasks-redis-password.secret_id
    role = "roles/secretmanager.secretAccessor"
    member = format("serviceAccount:%s", var.gke_terraform_sa_email)
}

# ---------------------------------------------------------------
# 3. GKE Cluster authorization
# The pod runs as the Kubernetes Service Account "ape-tasks" in the namespace of the
# environment (var.toto_environment: dev or prod). Through Workload Identity Federation
# for GKE, it is this principal in IAM: roles are granted to it directly (no Google SA, no key).
# ---------------------------------------------------------------
locals {
    ape_tasks_gke_principal = format(
        "principal://iam.googleapis.com/projects/%s/locations/global/workloadIdentityPools/%s.svc.id.goog/subject/ns/%s/sa/ape-tasks",
        var.gke_project_number,
        var.gke_project_id,
        var.toto_environment,
    )
}
resource "google_project_iam_member" "ape-tasks-gke-role-secretmanagedaccessor" {
    project = var.gcp_pid
    role = "roles/secretmanager.secretAccessor"
    member = local.ape_tasks_gke_principal
}
# ape-tasks publishes the agent-coder tasks (topic agentcodertasks, see pubsub.tf), on that topic only
resource "google_pubsub_topic_iam_member" "ape-tasks-gke-agent-coder-tasks-publisher" {
    project = var.gcp_pid
    topic = google_pubsub_topic.topic_agent_coder_tasks.name
    role = "roles/pubsub.publisher"
    member = local.ape_tasks_gke_principal
}
# ape-tasks writes the Task Files (coder/{taskId}/task.json) to the agents-data bucket (gcs.tf), and
# archives the agent reasoning stream: it overwrites {agentFolder}/{taskId}/events.json at the end of each run
# (needs storage.objects.delete) and reads it back for GET /tasks/{taskId}/events (needs storage.objects.get).
# objectUser (get, list, create, update, delete) covers all of that.
resource "google_storage_bucket_iam_member" "ape-tasks-gke-agents-data-user" {
    bucket = google_storage_bucket.agents-data-bucket.name
    role = "roles/storage.objectUser"
    member = local.ape_tasks_gke_principal
}

# ---------------------------------------------------------------
# 4. Cloud Run
# ---------------------------------------------------------------
# 4.1. Service Account the Cloud Run service runs as
resource "google_service_account" "ape-tasks-service-account" {
    account_id = "ape-tasks"
    display_name = "Ape Tasks Service Account"
}
resource "google_project_iam_member" "ape-tasks-role-secretmanagedaccessor" {
    project = var.gcp_pid
    role = "roles/secretmanager.secretAccessor"
    member = format("serviceAccount:%s", google_service_account.ape-tasks-service-account.email)
}
# Same as the GKE principal (section 3): publish on agentcodertasks, create Task Files in the agents-data bucket
resource "google_pubsub_topic_iam_member" "ape-tasks-agent-coder-tasks-publisher" {
    project = var.gcp_pid
    topic = google_pubsub_topic.topic_agent_coder_tasks.name
    role = "roles/pubsub.publisher"
    member = format("serviceAccount:%s", google_service_account.ape-tasks-service-account.email)
}
resource "google_storage_bucket_iam_member" "ape-tasks-agents-data-creator" {
    bucket = google_storage_bucket.agents-data-bucket.name
    role = "roles/storage.objectCreator"
    member = format("serviceAccount:%s", google_service_account.ape-tasks-service-account.email)
}

# 4.2. Github environment secrets used by the "Deploy to Cloud Run" step
resource "github_actions_environment_secret" "ape-tasks-secret-service-account" {
    repository = "ape-tasks"
    environment = var.gcp_pid
    secret_name = "SERVICE_ACCOUNT"
    plaintext_value = google_service_account.ape-tasks-service-account.email
}
resource "github_actions_environment_secret" "ape-tasks-secret-service-base-url" {
    repository = "ape-tasks"
    environment = var.gcp_pid
    secret_name = "SERVICE_BASE_URL"
    plaintext_value = format("https://ape-tasks-%s", var.cloud_run_endpoint_suffix)
}
resource "github_actions_environment_secret" "ape-tasks-secret-gale-broker-endpoint" {
    repository = "ape-tasks"
    environment = var.gcp_pid
    secret_name = "GALE_BROKER_URL"
    plaintext_value = format("https://gale-broker-%s/galebroker", var.cloud_run_endpoint_suffix)
}
