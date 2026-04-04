.PHONY: init plan apply apply-infra apply-config destroy destroy-config destroy-infra

# ── Terraform + Ansible orchestration ──
# Credentials: export TF_VAR_ibmcloud_api_key, TF_VAR_vcenter_*, TF_VAR_nsx_* before running.
# Or: source .env && export TF_VAR_ibmcloud_api_key=$IBMCLOUD_API_KEY (etc.)

init:
	cd terraform && terraform init

plan:
	cd terraform && terraform plan

apply: apply-infra apply-config
	@echo ""
	@echo "L2 extension deployed. Run: bash scripts/test/run-all.sh"

apply-infra:
	cd terraform && terraform init -input=false
	cd terraform && terraform apply -auto-approve
	bash gen-inventory.sh

apply-config:
	cd ansible && ansible-playbook playbooks/site.yml -i inventory/hosts.yml

destroy: destroy-config destroy-infra

destroy-config:
	cd ansible && ansible-playbook playbooks/teardown.yml -i inventory/hosts.yml || true

destroy-infra:
	cd terraform && terraform destroy -auto-approve
