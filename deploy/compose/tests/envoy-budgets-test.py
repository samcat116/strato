"""Run with Python 3, PyYAML, Docker Compose and a dependency-built Helm chart."""

import json
import os
from pathlib import Path
import subprocess
import unittest

import yaml

COMPOSE = Path(__file__).resolve().parents[1]
CHART = COMPOSE.parent / "helm/strato-control-plane"
DEFAULTS = {"persistent": (2048, 2048, 512), "general": (1024, 1024, 256)}
CUSTOM = {"persistent": (1801, 1802, 303), "general": (404, 405, 106)}
FIELDS = ("max_connections", "max_requests", "max_pending_requests")


def check_config(config, general, budgets):
    resources = config["static_resources"]
    clusters = {c["name"]: c for c in resources["clusters"]}
    for pool, name in (("persistent", "agent_persistent"), ("general", general)):
        cluster = clusters[name]
        assert cluster["circuit_breakers"]["thresholds"] == [
            {"priority": "DEFAULT", **dict(zip(FIELDS, budgets[pool]))}
        ], cluster
        assignment = cluster["load_assignment"]
        assert assignment["cluster_name"] == name
        assert assignment["endpoints"] == clusters[general]["load_assignment"]["endpoints"]
        endpoint = assignment["endpoints"][0]["lb_endpoints"][0]["endpoint"]
        assert endpoint["address"]["socket_address"]["address"] == "127.0.0.1"

    listener = next(item for item in resources["listeners"] if item["name"] == "agent_mtls_listener")
    chain = listener["filter_chains"][0]
    tls = chain["transport_socket"]["typed_config"]
    assert tls["require_client_certificate"] is True
    assert tls["common_tls_context"]["validation_context_sds_secret_config"]
    http = chain["filters"][0]["typed_config"]
    assert http["forward_client_cert_details"] == "SANITIZE_SET"
    assert {"upgrade_type": "websocket"} in http["upgrade_configs"]
    routes = http["route_config"]["virtual_hosts"][0]["routes"]
    for path in ("/agent/ws", "/agent/desired-state", "/agent/other", "/health"):
        route = next(r["route"] for r in routes if r["match"].get("path") == path
                     or ("prefix" in r["match"] and path.startswith(r["match"]["prefix"])))
        assert route["cluster"] == ("agent_persistent" if path in ("/agent/ws", "/agent/desired-state") else general)
        if path.startswith("/agent/"):
            assert route["timeout"] == "0s"


class EnvoyBudgets(unittest.TestCase):
    def test_compose(self):
        check_config(yaml.safe_load((COMPOSE / "spiffe/envoy.yaml").read_text()), "control_plane_upstream", DEFAULTS)
        env = {k: v for k, v in os.environ.items() if not k.startswith("ENVOY_")}
        env.update(dict.fromkeys(("POSTGRES_PASSWORD", "KEY_SERVICE_UNSEAL_KEY", "KEY_SERVICE_SECRET",
                                  "KEY_SERVICE_OPERATOR_PASSWORD", "CONTROL_PLANE_URL", "STRATO_HOSTNAME",
                                  "WEBAUTHN_RELYING_PARTY_ID", "WEBAUTHN_RELYING_PARTY_ORIGIN", "VALKEY_PASSWORD"), "fixture"))
        for budgets in (DEFAULTS, CUSTOM):
            expected = {}
            for pool, name in (("persistent", "agent_persistent"), ("general", "control_plane_upstream")):
                for key, value in zip(FIELDS, budgets[pool]):
                    if budgets is CUSTOM:
                        env[f"ENVOY_{pool}_{key}".upper()] = str(value)
                    expected[f"circuit_breakers.{name}.default.{key}"] = value
            output = subprocess.check_output(
                ["docker", "compose", "--env-file", "/dev/null", "-f", "docker-compose.yml",
                 "config", "--format", "json", "envoy"], cwd=COMPOSE, env=env, timeout=30)
            service = json.loads(output)["services"]["envoy"]
            command = service["command"]
            overlay = yaml.safe_load(command[command.index("--config-yaml") + 1])
            self.assertEqual(overlay["layered_runtime"]["layers"][0]["static_layer"], expected)

            # Also exercise the real command including the runtime overlay in CI.
            if os.environ.get("VALIDATE_ENVOY") == "1":
                subprocess.run(
                    ["docker", "run", "--rm", "--network", "none", "-v",
                     f"{COMPOSE}/spiffe/envoy.yaml:/etc/envoy/envoy.yaml:ro",
                     service["image"], *command, "--mode", "validate"],
                    check=True, timeout=120)

    def test_helm(self):
        for budgets in (DEFAULTS, CUSTOM):
            args = ["helm", "template", "budget-test", str(CHART), "-s", "templates/envoy-sidecar-configmap.yaml"]
            if budgets is CUSTOM:
                for pool, limits in budgets.items():
                    for key, value in zip(("maxConnections", "maxRequests", "maxPendingRequests"), limits):
                        args.extend(["--set", f"spire.envoy.circuitBreakers.{pool}.{key}={value}"])
            manifest = yaml.safe_load(subprocess.check_output(args, timeout=30))
            check_config(yaml.safe_load(manifest["data"]["envoy.yaml"]), "control_plane_local", budgets)


if __name__ == "__main__":
    unittest.main()
