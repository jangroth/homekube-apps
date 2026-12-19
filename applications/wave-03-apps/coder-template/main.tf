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

# One value per template, passed by the push job.
variable "mode" {
  type    = string
  default = "task"
  validation {
    condition     = contains(["task", "debug"], var.mode)
    error_message = "mode is task or debug"
  }
}

# In-cluster config from coderd's service account.
provider "kubernetes" {}

locals {
  namespace = "coder-workspaces"
  # renovate: datasource=docker depName=ghcr.io/jangroth/homekube-bakery/coder-workspace
  image = "ghcr.io/jangroth/homekube-bakery/coder-workspace:0.3.16@sha256:03c5645d62747eb6aff598069251c1c8baa9bc9ddc77b0aeb813f100444aae21"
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
  is_task   = var.mode == "task"
  repo      = local.is_task ? data.coder_parameter.repo[0].value : ""
  # Delivered over coder ssh after create; never a parameter or pod env.
  session_token_file = "/home/coder/.agent-vault/session-token"
  proxy_env          = "/home/coder/.agent-vault/env.sh"
  session_token_wait = 300
  proxy_host         = "agent-vault-proxy.agent-vault.svc:17323"
  # In-cluster and coderd (CODER_ACCESS_URL) bypass Agent Vault.
  no_proxy = "localhost,127.0.0.1,.svc,.cluster.local,192.168.86.248"
  # Agent Vault overwrites this placeholder with the installation token.
  gh_placeholder = "agent-vault-github"
  # gh api 'users/homekube-agent[bot]' --jq .id
  bot_name  = "homekube-agent[bot]"
  bot_email = "359748373+homekube-agent[bot]@users.noreply.github.com"
  static_env = {
    CURL_CA_BUNDLE          = local.ca_bundle
    GIT_SSL_CAINFO          = local.ca_bundle
    GIT_TERMINAL_PROMPT     = "0"
    NODE_EXTRA_CA_CERTS     = local.ca_bundle
    NODE_USE_ENV_PROXY      = "1" # plain node ignores HTTPS_PROXY without it; npm and Bun don't
    NO_PROXY                = local.no_proxy
    no_proxy                = local.no_proxy
    OPENCODE_CONFIG_CONTENT = local.opencode_config
    REQUESTS_CA_BUNDLE      = local.ca_bundle
    SSL_CERT_FILE           = local.ca_bundle
  }
  github_env = {
    BASH_ENV              = local.proxy_env # non-interactive bash, e.g. coder ssh <ws> -- <cmd>
    GH_NO_UPDATE_NOTIFIER = "1"
    GH_PROMPT_DISABLED    = "1"
    GH_TOKEN              = local.gh_placeholder
    GIT_AUTHOR_EMAIL      = local.bot_email
    GIT_AUTHOR_NAME       = local.bot_name
    GIT_COMMITTER_EMAIL   = local.bot_email
    GIT_COMMITTER_NAME    = local.bot_name
    GIT_CONFIG_COUNT      = "1"
    GIT_CONFIG_KEY_0      = "url.https://x-access-token:${local.gh_placeholder}@github.com/.insteadOf" # applied at request time; .git/config keeps the plain URL
    GIT_CONFIG_VALUE_0    = "https://github.com/"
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

data "coder_parameter" "repo" {
  count        = local.is_task ? 1 : 0
  name         = "repo"
  display_name = "Repository"
  description  = "A jangroth repo with its own Agent Vault bundle, e.g. agent-sandbox"
  type         = "string"
  mutable      = false
  validation {
    # Template import plans with an empty value; no default still makes it required.
    regex = "^([A-Za-z0-9][A-Za-z0-9._-]*)?$"
    error = "Enter just the repo name, like agent-sandbox (no owner or URL)"
  }
}

data "coder_parameter" "issue" {
  count        = local.is_task ? 1 : 0
  name         = "issue"
  display_name = "Issue"
  description  = "The issue this workspace works on"
  type         = "string"
  mutable      = false
  validation {
    regex = "^[0-9]*$"
    error = "Enter just the issue number, like 42"
  }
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

  env = local.is_task ? {
    TASK_REPO  = local.repo
    TASK_ISSUE = data.coder_parameter.issue[0].value
  } : {}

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

# The session token arrives over coder ssh, which needs login while this waits.
resource "coder_script" "session_token_and_clone" {
  count              = local.is_task ? 1 : 0
  agent_id           = coder_agent.main.id
  display_name       = "Agent Vault session token and clone"
  run_on_start       = true
  start_blocks_login = false
  script             = <<-EOT
    #!/bin/bash
    set -euo pipefail
    [ -n "${local.repo}" ] || { echo "no repo: task workspaces need the repo parameter" >&2; exit 1; }
    mkdir -p -m 700 "$(dirname ${local.session_token_file})"
    cat >${local.proxy_env} <<'ENV'
    if [ -s ${local.session_token_file} ]; then
      HTTPS_PROXY="http://x-agent-vault:$(cat ${local.session_token_file})@${local.proxy_host}"
      https_proxy="$HTTPS_PROXY"
      export HTTPS_PROXY https_proxy
    fi
    ENV
    for rc in ~/.bashrc ~/.profile; do
      grep -qxF '. ${local.proxy_env}' "$rc" 2>/dev/null || echo '. ${local.proxy_env}' >>"$rc"
    done

    waited=0
    until [ -s ${local.session_token_file} ]; do
      if [ "$waited" -ge ${local.session_token_wait} ]; then
        echo "no session token: ${local.session_token_file} not delivered within ${local.session_token_wait}s; deliver it, then restart the workspace" >&2
        exit 1
      fi
      sleep 5
      waited=$((waited + 5))
    done
    chmod 600 ${local.session_token_file}

    . ${local.proxy_env}
    if [ ! -d ~/${local.repo}/.git ]; then
      git clone https://github.com/jangroth/${local.repo} ~/${local.repo}
    fi
  EOT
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

    # System bundle plus homekube-ca (coderd) and Agent Vault's CA, so tools trust both without root.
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
      dynamic "env" {
        for_each = merge(local.static_env, local.is_task ? local.github_env : {})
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
