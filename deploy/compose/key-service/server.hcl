# OpenBao for the single-host Compose stack. It shares the control plane's
# network namespace and listens on loopback only, so nothing else can reach it
# and it needs no TLS.
ui           = false
api_addr     = "http://127.0.0.1:8200"
cluster_addr = "http://127.0.0.1:8201"

listener "tcp" {
  address         = "127.0.0.1:8200"
  cluster_address = "127.0.0.1:8201"
  tls_disable     = true
}

storage "raft" {
  path    = "/openbao/file"
  node_id = "key-service"
}

# Encrypts everything in the volume. The key is in .env, so a copy of the volume
# alone is useless, and a backup is useless without the key.
seal "static" {
  current_key_id = "1"
  current_key    = "env://KEY_SERVICE_UNSEAL_KEY"
}

# Every request, with secrets hashed, in the container's log.
audit "file" "stdout" {
  options = { file_path = "stdout" }
}
