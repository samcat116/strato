# What Strato needs inside OpenBao (ADR 0018). Used by the Compose stack and,
# through a link, by the Helm chart.
#
# OpenBao applies this once, when it starts on an empty volume, and then revokes
# the token it did it with. Editing this file changes nothing on a running
# installation: see "Change the rules" in docs/deployment/key-service.md.

initialize "certificates" {
  request "engine" {
    operation = "update"
    path      = "sys/mounts/guest-pki"
    data = {
      type        = "pki"
      description = "One certificate authority per Strato organization"
      config      = { max_lease_ttl = "87600h" }
    }
  }

  # The limits on a certificate that hold even if the control plane is broken
  # into: a name inside an organization's trust domain, never the platform's own,
  # at most a day of life, and no use as a certificate authority.
  request "rules" {
    operation = "update"
    path      = "guest-pki/roles/guest"
    data = {
      allowed_uri_sans                   = ["spiffe://org-*"]
      allow_localhost                    = false
      allow_ip_sans                      = false
      require_cn                         = false
      use_csr_common_name                = false
      use_csr_sans                       = false
      key_type                           = "any"
      key_usage                          = ["DigitalSignature"]
      server_flag                        = true
      client_flag                        = true
      basic_constraints_valid_for_non_ca = true
      max_ttl                            = "24h"
      not_before_duration                = "60s"
      # Short-lived and renewed all the time: storing them would only grow the
      # database.
      no_store                           = true
      generate_lease                     = false
    }
  }
}

initialize "control_plane" {
  # Create a signer, read its certificate, have a leaf signed. Not delete a
  # signer, not change the rules above, not ask for a key that can leave.
  request "policy" {
    operation = "update"
    path      = "sys/policies/acl/control-plane"
    data = {
      policy = <<-EOT
        path "guest-pki/issuers/generate/root/internal" { capabilities = ["update"] }
        path "guest-pki/issuer/+/json" { capabilities = ["read"] }
        path "guest-pki/issuer/+/sign/guest" { capabilities = ["update"] }
      EOT
    }
  }
  request "sign_in" {
    operation = "update"
    path      = "sys/auth/approle"
    data      = { type = "approle" }
  }
  request "role" {
    operation = "update"
    path      = "auth/approle/role/control-plane"
    data = {
      role_id                 = "control-plane"
      token_policies          = ["control-plane"]
      token_no_default_policy = true
      token_type              = "batch"
      token_ttl               = "15m"
      token_max_ttl           = "15m"
      secret_id_ttl           = "0"
      secret_id_num_uses      = 0
    }
  }
  request "secret" {
    operation = "update"
    path      = "auth/approle/role/control-plane/custom-secret-id"
    data = {
      secret_id = {
        eval_type       = "string"
        eval_source     = "env"
        env_var         = "KEY_SERVICE_SECRET"
        require_present = true
      }
    }
  }
}

# People sign in as `operator` for backups and changes. Even they cannot read a
# signing key: the engine has no call for it.
initialize "operator" {
  request "policy" {
    operation = "update"
    path      = "sys/policies/acl/operator"
    data = {
      policy = <<-EOT
        path "*" { capabilities = ["create", "read", "update", "patch", "delete", "list", "sudo"] }
      EOT
    }
  }
  request "sign_in" {
    operation = "update"
    path      = "sys/auth/userpass"
    data      = { type = "userpass" }
  }
  request "user" {
    operation = "update"
    path      = "auth/userpass/users/operator"
    data = {
      token_policies = ["operator"]
      token_ttl      = "1h"
      token_max_ttl  = "8h"
      password = {
        eval_type       = "string"
        eval_source     = "env"
        env_var         = "KEY_SERVICE_OPERATOR_PASSWORD"
        require_present = true
      }
    }
  }
}
