# Strato agent tests

The agent package uses Swift Testing for unit, contract, and host-gated
integration coverage. Run the complete package suite from the repository root:

```bash
swift test --package-path agent
```

Use `--filter <suite-or-test>` for a focused run. The suite is split into
`StratoAgentTests` (core planning and protocols), `StratoAgentPlatformTests`,
`StratoAgentStorageTests`, `StratoAgentSPIFFETests`, and
`StratoAgentRuntimeTests`. Runtime tests import `StratoAgentRuntime`; the
`StratoAgent` executable contains only the process entry point. Domain XML
tests import the `StratoAgentDomainXML` leaf directly when they exercise its
package-internal parser.

Shared fakes and fixtures live beside their domain tests. Domain XML golden
files live in `StratoAgentTests/Goldens/DomainXML`.
Some Linux driver suites require their named host tools or services and report
those requirements in the test source.


### Peered gateway witness (opt-in, isolated Linux)

`OVNGatewayHostsTests.realPeeredWitnessGatesMove` combines a disposable OVN
northbound database with a synthetic independent ARP router on a veth pair.
The ordinary tests inject witness results; this opt-in fixture exercises the
actual `NetworkServiceLinux.peeredUpstreamAnswers` host observation and raw
packet path, cuts and restores the dedicated local test link, and drives the
gateway-watch entry point with simulated BFD reachability.

Run the following **only in a disposable Docker container, with its own
network namespace (never host networking), NET_ADMIN and NET_RAW**. Install
iproute2, python3, ovsdb-server and the OVN northbound schema, then run:

```bash
STRATO_TEST_PEERED_ISOLATED_CONTAINER=1 \
  bash agent/Tests/peered-gateway-witness-fixture.sh \
  swift test --package-path agent --filter OVNGatewayHostsTests
```

The harness refuses to reuse existing interfaces, creates a private veth pair
and removes it on exit. This tests local L2 evidence plus database decisions,
not OVN BFD, actual remote power failure, guest traffic or the dual-host
peered dataplane. Those require a separate disposable lab acceptance run.
