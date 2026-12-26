terraform {
  required_version = ">= 1.6"
}

resource "terraform_data" "lab" {
  input = "argocd-iac-lab"
}

output "message" {
  value = terraform_data.lab.output
}
