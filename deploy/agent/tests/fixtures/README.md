`host-v0.1.6/` has the files that v0.1.6's `install.sh` left on a host with telemetry, guest identity and a trust
bundle, before the choices were written down. `host-v0.1.6-choices.conf` is what can be worked out from them.
`install-sh-test.sh` and the agent's `HostSetupOptionsTests` both compare with it, because both work it out.
