"""Cloud-init user data: the build's own installer, a test CA, and a client."""
import sys
from email.mime.multipart import MIMEMultipart
from email.mime.text import MIMEText
work = sys.argv[1]
read = lambda name: open(f"{work}/{name}").read()
ca = "".join("     " + line + "\n" for line in read("ca.pem").splitlines())
config = f"""#cloud-config
ssh_authorized_keys: ["{read('id.pub').strip()}"]
disable_root: false
bootcmd: ["grep -q github /etc/hosts || echo 10.0.2.100 github.com >> /etc/hosts"]
manage_etc_hosts: false
package_update: false
ca_certs:
  trusted:
   - |
{ca}
"""
client = """#!/bin/sh
# An unmodified go-spiffe client. It starts before or after the daemon.
set -eu
curl -fsS --retry 5 -o /usr/local/bin/spiffe-client https://github.com/lab/spiffe-client
chmod 755 /usr/local/bin/spiffe-client
cat > /etc/systemd/system/lab-client.service <<'U'
[Unit]
After=strato-guest-identity.socket
[Service]
Environment=SPIFFE_ENDPOINT_SOCKET=unix:///run/spire/sockets/agent.sock
ExecStart=/usr/local/bin/spiffe-client
DynamicUser=yes
Restart=always
RestartSec=2
[Install]
WantedBy=multi-user.target
U
systemctl daemon-reload; systemctl enable --now lab-client
"""
message = MIMEMultipart()
for kind, name, text in [("cloud-config", "a.cfg", config),
                         ("x-shellscript", "strato-guest-identity-install.sh", read("install.sh")),
                         ("x-shellscript", "zz-lab-client.sh", client)]:
    part = MIMEText(text, kind, "us-ascii")
    part.add_header("Content-Disposition", "attachment", filename=name)
    message.attach(part)
open(f"{work}/user-data", "w").write(message.as_string())
