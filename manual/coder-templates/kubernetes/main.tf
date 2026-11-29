terraform {
  required_providers {
    coder = {
      source  = "coder/coder"
      version = "~> 2.20"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.5"
    }
  }
}

provider "coder" {}

# In-cluster config from coderd's service account.
provider "kubernetes" {}

locals {
  namespace = "coder-workspaces"
  # renovate: datasource=docker depName=ghcr.io/jangroth/homekube-bakery/coder-workspace
  image = "ghcr.io/jangroth/homekube-bakery/coder-workspace:0.3.4@sha256:f98e88c57ff3a0f6bc6d73bc34abc67fb2f11cfeacb80fa75e9f2d8d7a41d557"
  labels = {
    "app.kubernetes.io/name"     = "coder-workspace"
    "app.kubernetes.io/instance" = "coder-${data.coder_workspace.me.id}"
    "com.coder.resource"         = "true"
    "com.coder.workspace.id"     = data.coder_workspace.me.id
    "com.coder.workspace.name"   = data.coder_workspace.me.name
    "com.coder.user.id"          = data.coder_workspace_owner.me.id
    "com.coder.user.username"    = data.coder_workspace_owner.me.name
  }
  ca_bundle = "/etc/coder-ca/bundle.crt"
  model     = data.coder_parameter.model.value
  # In-cluster and coderd (CODER_ACCESS_URL) bypass Agent Vault.
  no_proxy = "localhost,127.0.0.1,.svc,.cluster.local,192.168.86.248"
  # Agent Vault overwrites these placeholders with the installation token.
  gh_placeholder = "agent-vault-github"
  # gh api users/homekube-agent%5Bbot%5D --jq .id
  bot_name  = "homekube-agent[bot]"
  bot_email = "359748373+homekube-agent[bot]@users.noreply.github.com"
  git_env = {
    GIT_AUTHOR_NAME     = local.bot_name
    GIT_AUTHOR_EMAIL    = local.bot_email
    GIT_COMMITTER_NAME  = local.bot_name
    GIT_COMMITTER_EMAIL = local.bot_email
    GIT_SSL_CAINFO      = local.ca_bundle
    GIT_TERMINAL_PROMPT = "0"
    # Rewritten at request time, so .git/config keeps the plain URL.
    GIT_CONFIG_COUNT      = "1"
    GIT_CONFIG_KEY_0      = "url.https://x-access-token:${local.gh_placeholder}@github.com/.insteadOf"
    GIT_CONFIG_VALUE_0    = "https://github.com/"
    GH_TOKEN              = local.gh_placeholder
    GH_PROMPT_DISABLED    = "1"
    GH_NO_UPDATE_NOTIFIER = "1"
  }
  # Aperture ignores the key; the egress's tailnet identity authenticates.
  opencode_config = jsonencode({
    model = "aperture/${local.model}"
    provider = {
      aperture = {
        npm  = "@ai-sdk/openai-compatible"
        name = "Aperture"
        options = {
          baseURL = "http://aperture-egress.aperture-egress.svc/v1"
          apiKey  = "ts-aperture-managed"
        }
        models = { (local.model) = { name = local.model } }
      }
    }
    permission = "allow"
    autoupdate = false
    share      = "disabled"
  })
}

data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

# Free-form so a new Aperture model needs no template change.
data "coder_parameter" "model" {
  name         = "model"
  display_name = "OpenCode model"
  description  = "An Aperture model ID, e.g. qwen/qwen3.8-27b"
  type         = "string"
  default      = "qwen/qwen3.8-27b"
  mutable      = true
}

data "coder_parameter" "memory" {
  name         = "memory"
  display_name = "Memory limit"
  type         = "string"
  default      = "1Gi"
  mutable      = true
  option {
    name  = "1 GiB"
    value = "1Gi"
  }
  option {
    name  = "2 GiB"
    value = "2Gi"
  }
}

resource "coder_agent" "main" {
  os   = "linux"
  arch = "arm64"

  metadata {
    display_name = "CPU"
    key          = "0_cpu"
    script       = "coder stat cpu"
    interval     = 10
    timeout      = 1
  }
  metadata {
    display_name = "Memory"
    key          = "1_mem"
    script       = "coder stat mem"
    interval     = 10
    timeout      = 1
  }
  metadata {
    display_name = "Home disk"
    key          = "2_home"
    script       = "coder stat disk --path $${HOME}"
    interval     = 60
    timeout      = 1
  }
}

# Survives stop (no count); removed with the workspace.
resource "kubernetes_persistent_volume_claim_v1" "home" {
  metadata {
    name      = "coder-${data.coder_workspace.me.id}-home"
    namespace = local.namespace
    labels    = local.labels
  }
  wait_until_bound = false
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "longhorn"
    resources {
      requests = {
        storage = "2Gi"
      }
    }
  }
}

resource "kubernetes_pod_v1" "main" {
  count = data.coder_workspace.me.start_count

  metadata {
    name      = "coder-${data.coder_workspace.me.id}"
    namespace = local.namespace
    labels    = local.labels
  }

  spec {
    security_context {
      run_as_user     = 1000
      run_as_group    = 1000
      fs_group        = 1000
      run_as_non_root = true
      seccomp_profile {
        type = "RuntimeDefault"
      }
    }

    affinity {
      node_affinity {
        required_during_scheduling_ignored_during_execution {
          node_selector_term {
            match_expressions {
              key      = "node-role.kubernetes.io/control-plane"
              operator = "DoesNotExist"
            }
          }
        }
      }
    }

    # System bundle plus homekube-ca (coderd) and Agent Vault's CA (its decrypted TLS), without root.
    init_container {
      name    = "ca-bundle"
      image   = local.image
      command = ["sh", "-c", "cat /etc/ssl/certs/ca-certificates.crt /etc/homekube-ca/homekube-ca.crt /etc/agent-vault-ca/agent-vault-ca.crt > ${local.ca_bundle}"]
      security_context {
        allow_privilege_escalation = false
        run_as_non_root            = true
      }
      resources {
        requests = {
          cpu    = "10m"
          memory = "16Mi"
        }
        limits = {
          cpu    = "100m"
          memory = "64Mi"
        }
      }
      volume_mount {
        name       = "coder-ca"
        mount_path = "/etc/coder-ca"
      }
      volume_mount {
        name       = "homekube-ca"
        mount_path = "/etc/homekube-ca"
        read_only  = true
      }
      volume_mount {
        name       = "agent-vault-ca"
        mount_path = "/etc/agent-vault-ca"
        read_only  = true
      }
    }

    container {
      name    = "dev"
      image   = local.image
      command = ["sh", "-c", coder_agent.main.init_script]

      # Container-level default (false) would override the pod's run_as_non_root.
      security_context {
        allow_privilege_escalation = false
        run_as_non_root            = true
      }

      env {
        name  = "CODER_AGENT_TOKEN"
        value = coder_agent.main.token
      }
      env {
        name  = "SSL_CERT_FILE"
        value = local.ca_bundle
      }
      env {
        name  = "CURL_CA_BUNDLE"
        value = local.ca_bundle
      }
      env {
        name  = "NODE_EXTRA_CA_CERTS"
        value = local.ca_bundle
      }
      env {
        name  = "REQUESTS_CA_BUNDLE"
        value = local.ca_bundle
      }
      env {
        name  = "OPENCODE_CONFIG_CONTENT"
        value = local.opencode_config
      }
      # Session token only; the real GitHub token stays in Agent Vault.
      env {
        name = "HTTPS_PROXY"
        value_from {
          secret_key_ref {
            name = "agent-vault-session"
            key  = "HTTPS_PROXY"
          }
        }
      }
      env {
        name  = "NO_PROXY"
        value = local.no_proxy
      }
      env {
        name  = "no_proxy"
        value = local.no_proxy
      }
      dynamic "env" {
        for_each = local.git_env
        content {
          name  = env.key
          value = env.value
        }
      }

      resources {
        requests = {
          cpu    = "100m"
          memory = "128Mi"
        }
        limits = {
          cpu    = "1"
          memory = data.coder_parameter.memory.value
        }
      }

      volume_mount {
        name       = "home"
        mount_path = "/home/coder"
      }
      volume_mount {
        name       = "coder-ca"
        mount_path = "/etc/coder-ca"
        read_only  = true
      }
    }

    volume {
      name = "home"
      persistent_volume_claim {
        claim_name = kubernetes_persistent_volume_claim_v1.home.metadata[0].name
      }
    }
    volume {
      name = "coder-ca"
      empty_dir {}
    }
    volume {
      name = "homekube-ca"
      config_map {
        name = "homekube-ca"
      }
    }
    volume {
      name = "agent-vault-ca"
      config_map {
        name = "agent-vault-ca"
      }
    }
  }
}
