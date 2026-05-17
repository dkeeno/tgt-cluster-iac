# =============================================================================
# argocd.tf — ArgoCD Helm release + bootstrap Application + GitHub credentials
# =============================================================================
#
# Same chart, same version family as the GCP project. AWS-specific bits:
#
# 1. Service type ClusterIP (NOT internal NLB) — access via SSM port-
#    forward to the bastion. Matches the dev-eks-project convention and
#    avoids a 2nd ALB just for the UI.
#
# 2. Repo credential Secret holds the GitHub PAT (not GitLab token). The
#    PAT lives in our local env (~/.mcp-servers/github-mcp-server/.env)
#    and gets injected via Terraform var → k8s Secret.
#
# 3. NAP-equivalent eviction protection — Karpenter under Auto Mode
#    consolidates underused nodes. Add safe-to-evict=false to keep
#    ArgoCD's UI WebSocket + repo-server caches alive across consolidator
#    cycles. Same lesson as GCP `autopilot_pin_long_lived_pods`.
#
# 4. The bootstrap Application is the "app of apps" — points at the
#    tgt-manifests gitops repo's argocd-apps/ folder. ArgoCD reads the
#    ApplicationSet YAML there, generates per-app Applications, syncs
#    them. Same pattern as tgt-02.

# -----------------------------------------------------------------------------
# Inputs not in variables.tf — keeps the secret-handling local
# -----------------------------------------------------------------------------
variable "github_pat_for_argocd" {
  description = "GitHub PAT with read access to the tgt-manifests repo. Sourced from GITHUB_TOKEN env var via TF_VAR_github_pat_for_argocd."
  type        = string
  sensitive   = true
}

variable "gitops_repo_url" {
  description = "Full HTTPS URL of the gitops repo ArgoCD reads. e.g. https://github.com/dkeeno/tgt-manifests.git"
  type        = string
  default     = "https://github.com/dkeeno/tgt-manifests.git"
}

# -----------------------------------------------------------------------------
# Namespace
# -----------------------------------------------------------------------------
# NOTE on the destroy provisioner below:
#   helm uninstall keeps the ArgoCD CRDs (resources.keep policy), which means
#   leftover Application / AppProject / ApplicationSet custom resources stay
#   in the namespace with `resources-finalizer.argocd.argoproj.io`. With the
#   ArgoCD controller already torn down by `helm uninstall`, nothing processes
#   those finalizers — so namespace deletion blocks forever and Terraform hits
#   `context deadline exceeded` (observed 2026-05-17 destroy run 25989237856).
#
#   The provisioner runs BEFORE the namespace is deleted, force-clears the
#   finalizers on every ArgoCD CR via kubectl patch, then namespace deletion
#   proceeds cleanly. The workflow installs kubectl + aws CLI in the destroy
#   job (see .github/workflows/terraform.yml).
#
#   Hardcoded cluster_name + region because destroy-time provisioners cannot
#   reference `var.*` — only `self`, `count.index`, `each.key`. The values
#   here MUST match var.cluster_name and var.aws_region in variables.tf.
resource "kubernetes_namespace" "argocd" {
  metadata {
    name = "argocd"
    labels = {
      "managed-by" = "terraform"
    }
  }

  # Destroy-time finalizer cleanup. Runs immediately before namespace delete.
  # `|| true` on every patch — these resources may not exist (fresh cluster,
  # or already cleaned by a prior partial destroy), and we never want the
  # provisioner to fail the destroy.
  #
  # Two-layer cleanup:
  #   1. Patch finalizers off every leftover ArgoCD CR (Application, AppProject,
  #      ApplicationSet). These finalizers normally block the namespace from
  #      terminating once the controller is gone.
  #   2. Force-empty `spec.finalizers` on the namespace itself via the
  #      /finalize subresource. This is the standard k8s "stuck namespace"
  #      recovery — it bypasses the namespace controller entirely and causes
  #      the namespace to delete within seconds, regardless of in-namespace
  #      resources. Required because the CR-finalizer patches alone don't
  #      always succeed: an ArgoCD destroy run on 2026-05-17 (run 25989709626)
  #      patched CRs successfully but still hit `context deadline exceeded` —
  #      something else (likely the namespace controller failing to enumerate
  #      a leftover CRD) was holding spec.finalizers=[kubernetes] indefinitely.
  provisioner "local-exec" {
    when    = destroy
    command = <<-EOT
      set -e
      echo "[finalizer-cleanup] updating kubeconfig for tgt-eks-01"
      aws eks update-kubeconfig --name tgt-eks-01 --region us-east-1 || true

      echo "[finalizer-cleanup] patching ArgoCD Application finalizers"
      kubectl patch applications.argoproj.io -n argocd --all \
        --type=merge -p '{"metadata":{"finalizers":null}}' 2>/dev/null || true

      echo "[finalizer-cleanup] patching ArgoCD AppProject finalizers"
      kubectl patch appprojects.argoproj.io -n argocd --all \
        --type=merge -p '{"metadata":{"finalizers":null}}' 2>/dev/null || true

      echo "[finalizer-cleanup] patching ArgoCD ApplicationSet finalizers"
      kubectl patch applicationsets.argoproj.io -n argocd --all \
        --type=merge -p '{"metadata":{"finalizers":null}}' 2>/dev/null || true

      echo "[finalizer-cleanup] force-clearing namespace spec.finalizers via /finalize"
      # The /finalize subresource accepts a Namespace object with finalizers=[]
      # and immediately empties the field. Requires `jq` (always present on
      # ubuntu-latest GH runner). Wrapped in `|| true` so a missing namespace
      # (already gone) does not fail the destroy.
      if kubectl get namespace argocd >/dev/null 2>&1; then
        kubectl get namespace argocd -o json \
          | jq '.spec.finalizers = []' \
          | kubectl replace --raw "/api/v1/namespaces/argocd/finalize" -f - \
            >/dev/null 2>&1 || true
        echo "[finalizer-cleanup] namespace /finalize called"
      else
        echo "[finalizer-cleanup] namespace already gone, nothing to /finalize"
      fi

      echo "[finalizer-cleanup] done"
    EOT
  }
}

# -----------------------------------------------------------------------------
# Helm release — argo-cd chart
# -----------------------------------------------------------------------------
resource "helm_release" "argocd" {
  name       = "argocd"
  namespace  = kubernetes_namespace.argocd.metadata[0].name
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argo-cd"
  version    = "7.7.5" # pin — bump deliberately

  # 12 min — Auto Mode needs ~2 min to provision the first Karpenter node before
  # any pod can schedule. Then ArgoCD's 5 pods (controller, server, repo-server,
  # redis, applicationset-controller) image-pull + start. 5 min was too tight.
  timeout = 720
  wait    = true

  values = [
    yamlencode({
      global = {
        # Annotations applied to every chart-managed pod. Pin against
        # Karpenter consolidation so UI WebSockets + caches survive.
        podAnnotations = {
          "karpenter.sh/do-not-disrupt" = "true"
        }
      }

      configs = {
        params = {
          # Sandbox: --insecure means no TLS on argocd-server. We access
          # via SSM port-forward over loopback, so the cleartext is local-
          # only. Production: enable TLS via cert-manager + Let's Encrypt.
          "server.insecure" = true
        }

        # Tighten the git poll interval. Default 3 min; we want < 1 min
        # so the Image Updater commit lands in pods quickly.
        cm = {
          "timeout.reconciliation" = "30s"
        }
      }

      controller = {
        # Run as 1 replica for sandbox. Production uses 2-3 with sharding.
        replicas = 1
      }

      server = {
        # Internal NLB — EKS Auto Mode provisions it via the built-in NLB
        # controller. Reachable from inside the VPC (bastion + workloads),
        # NOT internet-exposed.
        #
        # CRITICAL: spec.loadBalancerClass = "eks.amazonaws.com/nlb" is
        # REQUIRED on Auto Mode. Without it, the Service falls through to
        # the legacy in-tree cloud-controller-manager — which doesn't
        # exist on Auto Mode — and the LB silently never gets created.
        # The Service stays "EnsuringLoadBalancer" forever.
        service = {
          type              = "LoadBalancer"
          loadBalancerClass = "eks.amazonaws.com/nlb"
          annotations = {
            "service.beta.kubernetes.io/aws-load-balancer-scheme"          = "internal"
            "service.beta.kubernetes.io/aws-load-balancer-nlb-target-type" = "ip"
          }
        }
      }

      # Image Updater write-back uses git push to gitops repo via PAT.
      # No further config needed here — the repo credential secret below
      # is what ArgoCD reads.

      # Disable dex (no SSO for sandbox). 1 less pod, 1 less thing to break.
      dex = {
        enabled = false
      }

      # Notifications: off in sandbox. Add later if we want Slack/PagerDuty.
      notifications = {
        enabled = false
      }
    })
  ]

  depends_on = [
    aws_eks_cluster.this,
    aws_eks_access_policy_association.admins_cluster_admin,
  ]
}

# -----------------------------------------------------------------------------
# Repo credential — GitHub PAT for tgt-manifests
# -----------------------------------------------------------------------------
# ArgoCD reads any Secret in the argocd namespace labeled
# argocd.argoproj.io/secret-type=repository as a repo credential.
resource "kubernetes_secret" "gitops_repo_credentials" {
  metadata {
    name      = "argocd-repo-credentials-tgt-manifests"
    namespace = kubernetes_namespace.argocd.metadata[0].name

    labels = {
      "argocd.argoproj.io/secret-type" = "repository"
    }
  }

  data = {
    type     = "git"
    url      = var.gitops_repo_url
    username = "git" # any non-empty string works; PAT goes in password
    password = var.github_pat_for_argocd
  }

  type = "Opaque"

  depends_on = [helm_release.argocd]
}

# -----------------------------------------------------------------------------
# Bootstrap Application — the "app of apps" entry point
# -----------------------------------------------------------------------------
# Points ArgoCD at the gitops repo's argocd-apps/ folder. ArgoCD then
# discovers the ApplicationSet there and generates per-app Applications.
resource "kubectl_manifest" "bootstrap_application" {
  yaml_body = yamlencode({
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "Application"
    metadata = {
      name      = "bootstrap"
      namespace = kubernetes_namespace.argocd.metadata[0].name
      labels = {
        "managed-by" = "terraform"
      }
      finalizers = [
        # Cascade-delete child resources when the bootstrap App is deleted.
        "resources-finalizer.argocd.argoproj.io"
      ]
    }
    spec = {
      project = "default"
      source = {
        repoURL        = var.gitops_repo_url
        targetRevision = "HEAD"
        path           = "argocd-apps"
      }
      destination = {
        server    = "https://kubernetes.default.svc"
        namespace = "argocd"
      }
      syncPolicy = {
        automated = {
          prune    = true
          selfHeal = true
        }
        syncOptions = ["CreateNamespace=true", "ServerSideApply=true"]
      }
    }
  })

  depends_on = [
    helm_release.argocd,
    kubernetes_secret.gitops_repo_credentials,
  ]
}
