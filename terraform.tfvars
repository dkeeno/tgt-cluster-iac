# =============================================================================
# terraform.tfvars — committed values (no secrets)
# =============================================================================

aws_account_id = "784916389752"
aws_region     = "us-east-1"
name_prefix    = "tgt"

# ----- Network -----
vpc_cidr             = "10.1.0.0/16"
azs                  = ["us-east-1a", "us-east-1b", "us-east-1c"]
public_subnet_cidrs  = ["10.1.0.0/24", "10.1.1.0/24", "10.1.2.0/24"]
private_subnet_cidrs = ["10.1.10.0/24", "10.1.11.0/24", "10.1.12.0/24"]

# ----- EKS -----
cluster_name       = "tgt-eks-01"
kubernetes_version = "1.31"

# NOTE: tgt-github-actions is NOT listed here — it gets cluster-admin
# automatically because it's the principal that creates the cluster,
# via bootstrap_cluster_creator_admin_permissions=true in eks.tf.
# Listing it here would cause a 409 ResourceInUseException on apply.
cluster_admin_principal_arns = [
  "arn:aws:iam::784916389752:user/agentic-ai-user",
]

# ----- Bastion -----
bastion_instance_type = "t3.medium"

# ----- ECR -----
# Single repo `tgt-images` is hardcoded in ecr.tf per HARD RULE.
# No ecr_repos variable.

# NOTE: ECR Pull-Through Cache Rule prefixes are unique per AWS ACCOUNT,
# not per ECR repo. The sbx env already owns "docker-hub" in this account,
# so the tgt env must use a distinct prefix to coexist.
ecr_pull_through_caches = {
  tgt-docker-hub = {
    upstream_registry_url = "public.ecr.aws"
  }
}
