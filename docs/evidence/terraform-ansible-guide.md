# Evidence: Deploy a stretched L2 network with Terraform and Ansible

## make-targets
- **Statement:** the steps run the `make` targets `init`, `plan`, `apply-infra`, `apply-config` and `destroy`, and the variables in the defaults table.
- **Source:** `Makefile`, `terraform/variables.tf`, `terraform/terraform.tfvars` (`jumbo_frames = true`), `gen-inventory.sh`.
- **Not tested:** no Terraform or Ansible run is recorded in the repository. The "about 15 minutes", "about 10 minutes" and "about 40 resources" figures have no run file.
