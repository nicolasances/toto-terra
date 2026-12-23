# ds-site: the Toto design system site (apps/ds-site of the toto-ui repo).
# Artifact Registry, GitHub environment and Cloud Run service account. Same as ape-ui.tf,
# without the API variables: the site has no sign-in and calls no API.

locals {
    # ds-site lives in the toto-ui monorepo (apps/ds-site)
    ds_site_repo = "toto-ui"
}

# ---------------------------------------------------------------
# 1. Artifact Repository
# ---------------------------------------------------------------
resource "google_artifact_registry_repository" "ds-site-registry" {
    location = var.gcp_region
    repository_id = "ds-site"
    format = "DOCKER"
    description = "Toto Design site Artifact Registry"
    labels = {
        "created_by" = "terraform"
        "project" = var.gcp_pid
    }

    # KEEP takes precedence over DELETE: the 10 most recent versions are never deleted,
    # so the image running on GKE (deployed by CI) and a few rollback targets always stay available.
    cleanup_policy_dry_run = false
    cleanup_policies {
        id     = "keep-recent-versions"
        action = "KEEP"
        most_recent_versions {
            keep_count = 10
        }
    }
    cleanup_policies {
        id     = "delete-old"
        action = "DELETE"
        condition {
            tag_state  = "ANY"
            older_than = "604800s"  # 7 days
        }
    }
}

# The GKE nodes (service account gke-nodes of the GKE project) pull the images of this repository
resource "google_artifact_registry_repository_iam_member" "ds-site-registry-gke-reader" {
    project = google_artifact_registry_repository.ds-site-registry.project
    location = google_artifact_registry_repository.ds-site-registry.location
    repository = google_artifact_registry_repository.ds-site-registry.name
    role = "roles/artifactregistry.reader"
    member = format("serviceAccount:gke-nodes@%s.iam.gserviceaccount.com", var.gke_project_id)
}

# ---------------------------------------------------------------
# 2. Github environment, secrets & variables (used by .github/workflows/deploy-ds-site.yml)
# The environment is named after var.toto_environment (dev or prod), as in release-ds-site-dev.yml and release-ds-site-prod.yml.
# ---------------------------------------------------------------
resource "github_repository_environment" "ds-site-github-environment" {
    repository = local.ds_site_repo
    environment = var.toto_environment
}
resource "github_actions_environment_secret" "ds-site-secret-cicdsakey" {
    repository = local.ds_site_repo
    environment = github_repository_environment.ds-site-github-environment.environment
    secret_name = "CICD_SERVICE_ACCOUNT"
    plaintext_value = jsonencode(jsondecode(base64decode(google_service_account_key.toto-cicd-sa-key.private_key)))
}
resource "github_actions_environment_secret" "ds-site-secret-gcppid" {
    repository = local.ds_site_repo
    environment = github_repository_environment.ds-site-github-environment.environment
    secret_name = "GCP_PID"
    plaintext_value = var.gcp_pid
}

# The GKE cluster the pipeline deploys to (kubectl set image), and the namespace of this environment (dev or prod)
resource "github_actions_environment_variable" "ds-site-var-gke-project-id" {
    repository = local.ds_site_repo
    environment = github_repository_environment.ds-site-github-environment.environment
    variable_name = "GKE_PROJECT_ID"
    value = var.gke_project_id
}
resource "github_actions_environment_variable" "ds-site-var-gke-cluster-name" {
    repository = local.ds_site_repo
    environment = github_repository_environment.ds-site-github-environment.environment
    variable_name = "GKE_CLUSTER_NAME"
    value = var.gke_cluster_name
}
resource "github_actions_environment_variable" "ds-site-var-gke-cluster-location" {
    repository = local.ds_site_repo
    environment = github_repository_environment.ds-site-github-environment.environment
    variable_name = "GKE_CLUSTER_LOCATION"
    value = var.gke_cluster_location
}
resource "github_actions_environment_variable" "ds-site-var-gke-namespace" {
    repository = local.ds_site_repo
    environment = github_repository_environment.ds-site-github-environment.environment
    variable_name = "GKE_NAMESPACE"
    value = var.toto_environment
}

# ---------------------------------------------------------------
# 3. Cloud Run
# ---------------------------------------------------------------
# The service account Cloud Run runs the site as. It has no roles: the site calls no API.
resource "google_service_account" "ds-site-service-account" {
    account_id = "ds-site"
    display_name = "Toto Design site Service Account"
}
resource "github_actions_environment_secret" "ds-site-secret-service-account" {
    repository = local.ds_site_repo
    environment = github_repository_environment.ds-site-github-environment.environment
    secret_name = "SERVICE_ACCOUNT"
    plaintext_value = google_service_account.ds-site-service-account.email
}
