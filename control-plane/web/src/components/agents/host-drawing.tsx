"use client";

import { useState } from "react";

import type { Agent, HostNetworkPort } from "@/types/api";
import { DetailRow, DetailRows, PageSection } from "./detail-rows";
import { HostCapacity } from "./host-capacity";
import { HostPorts } from "./host-ports";
import { formatBitRate, mainPort, portLink, portRole } from "./host-model";

function portAddresses(port: HostNetworkPort): string {
  if (!port.addresses) return "Unknown";
  if (port.addresses.length > 0) return port.addresses.join(", ");
  return port.attachedTo ? `None, it belongs to ${port.attachedTo}` : "None";
}

function portTraffic(port: HostNetworkPort): string {
  if (port.receivedBitsPerSecond == null || port.sentBitsPerSecond == null) {
    return "Not measured yet";
  }
  return `${formatBitRate(port.receivedBitsPerSecond)} in, ${formatBitRate(port.sentBitsPerSecond)} out`;
}

function PortDetails({ port }: { port: HostNetworkPort }) {
  const facts: [label: string, value: string | number | undefined, mono?: boolean][] = [
    ["Link", port.linkUp && port.speedMbps ? `Up, ${portLink(port)}` : portLink(port)],
    ["Traffic", portTraffic(port)],
    ["Addresses", portAddresses(port)],
    ["Card", port.cardModel],
    ["MAC address", port.macAddress, true],
    ["MTU", port.mtu],
    ["Driver", port.driver],
    ["Errors since boot", port.errorCount?.toLocaleString("en-US")],
  ];
  return (
    <section aria-live="polite" className="text-sm">
      <h2 className="mb-3 flex flex-wrap items-baseline gap-x-2">
        <span className="font-mono text-info">{port.name}</span>
        <span className="font-semibold text-foreground">{portRole(port)}</span>
      </h2>
      <dl className="grid grid-cols-2 gap-x-6 gap-y-4 @3xl:grid-cols-4">
        {facts
          .filter(([, value]) => value != null)
          .map(([label, value, mono]) => (
            <div key={label} className="min-w-0">
              <dt className="text-muted-foreground">{label}</dt>
              <dd
                className={
                  mono
                    ? "font-mono text-xs/5 break-words text-foreground"
                    : "break-words text-foreground"
                }
              >
                {value}
              </dd>
            </div>
          ))}
      </dl>
    </section>
  );
}

/**
 * The host as one outline: what is inside it, its network ports on the edge,
 * and the facts about one port below.
 */
export function HostDrawing({ agent }: { agent: Agent }) {
  const [pickedPort, setPickedPort] = useState<string>();
  const ports = agent.networkPorts ?? [];
  const port =
    ports.find(({ name }) => name === pickedPort) ?? mainPort(ports);

  return (
    <div className="@container space-y-8">
      <div>
        <div
          className={
            ports.length > 0
              ? "rounded-t-md border-2 border-b-0 border-foreground p-4 @2xl:p-6"
              : "rounded-md border-2 border-foreground p-4 @2xl:p-6"
          }
        >
          <HostCapacity agent={agent} />
        </div>
        {ports.length > 0 && (
          <HostPorts
            ports={ports}
            pickedName={port?.name}
            onPick={setPickedPort}
          />
        )}
      </div>
      {port ? (
        <PortDetails port={port} />
      ) : (
        <p className="text-sm text-muted-foreground">
          {agent.networkPorts
            ? "The agent found no network cards in this host."
            : "This agent hasn't reported its network ports. It does so once it runs a version that can."}
        </p>
      )}
    </div>
  );
}

function PortNames({ ports }: { ports: HostNetworkPort[] }) {
  return (
    <span className="font-mono text-xs/5">
      {ports.map(({ name }) => name).join(", ")}
    </span>
  );
}

/** How the host reaches the network. */
export function HostNetworking({ agent }: { agent: Agent }) {
  const ports = agent.networkPorts ?? [];
  const uplink = ports.filter((port) => port.carriesVmUplink);
  const tunnels = ports.filter((port) => port.carriesTunnels);
  const defaultRoute = ports.filter((port) => port.carriesDefaultRoute);
  const addresses = agent.hostAddresses ?? [];

  return (
    <PageSection title="Networking">
      <DetailRows>
        <DetailRow label="VM networks">
          {agent.networkCapability === "overlay"
            ? "Overlay (OVN)"
            : agent.networkCapability === "user_mode"
              ? "User mode (SLIRP)"
              : "Unknown"}
        </DetailRow>
        <DetailRow label="Site uplink">
          {agent.uplinkReady == null ? null : agent.uplinkReady ? (
            "Working"
          ) : (
            <span className="text-warning">Not working</span>
          )}
        </DetailRow>
        <DetailRow label="VM traffic leaves on">
          {uplink.length > 0 ? <PortNames ports={uplink} /> : null}
        </DetailRow>
        <DetailRow label="Tunnels use">
          {tunnels.length > 0 ? <PortNames ports={tunnels} /> : null}
        </DetailRow>
        <DetailRow label="Default route">
          {defaultRoute.length > 0 ? <PortNames ports={defaultRoute} /> : null}
        </DetailRow>
        <DetailRow label="Host addresses">
          {addresses.length > 0 ? (
            <ul className="font-mono text-xs/5">
              {addresses.map((address) => (
                <li key={address}>{address}</li>
              ))}
            </ul>
          ) : null}
        </DetailRow>
      </DetailRows>
    </PageSection>
  );
}
