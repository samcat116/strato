"use client";

import { useRef, useState } from "react";
import { useQuery, useQueryClient } from "@tanstack/react-query";

import { CheckboxField } from "@/components/ui/checkbox-field";
import { CopyableCode } from "@/components/ui/copyable-code";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { sitesApi } from "@/lib/api/sites";
import { errorMessage } from "@/lib/errors";
import type { Site } from "@/types/api";

type UplinkType = "lan" | "peered" | "bgp";

const typeHints: Record<UplinkType, string> = {
  lan: "Floating IPs come from the network that the hosts and your router are on.",
  peered:
    "Hosts tell each other where each floating IP is. Your router only needs static routes to an address that the hosts share. All hosts must be in one subnet.",
  bgp: "Each host tells your routers over BGP which floating IPs it has. First set every host's loopback address and links in its agent's configuration.",
};

/** How a site's hosts reach the outside network. */
export function UplinkDialog({ site, onClose }: { site: Site; onClose: () => void }) {
  const queryClient = useQueryClient();
  const queryKey = ["sites", site.id, "uplink"];
  const { data, error } = useQuery({
    queryKey,
    queryFn: ({ signal }) => sitesApi.getUplink(site.id, signal),
  });
  // Set by a save that leaves the operator something to do in this dialog.
  const staysOpen = useRef(false);
  // Undefined until edited, so the fields show what the site has.
  const [editedType, setType] = useState<UplinkType>();
  const [editedASNumber, setASNumber] = useState<string>();
  const [editedGateway, setGateway] = useState<string>();
  const [editedGateway6, setGateway6] = useState<string>();
  const [editedShared, setShared] = useState<string>();
  const [editedShared6, setShared6] = useState<string>();
  const [editedNat64, setNat64] = useState<"off" | "gateway" | "network">();
  const [editedPrefix, setPrefix] = useState<string>();
  const nat64 = editedNat64 ?? data?.nat64 ?? "off";
  const prefix = editedPrefix ?? data?.nat64Prefix ?? "64:ff9b::/96";
  const [editedAllowAll, setAllowAll] = useState<boolean>();
  const [editedHostIds, setHostIds] = useState<string[]>();

  const type = editedType ?? data?.type ?? "lan";
  const isPeered = type === "peered";
  const isBGP = type === "bgp";
  const asNumber = editedASNumber ?? data?.asNumber?.toString() ?? "";
  const shared = editedShared ?? data?.sharedAddress ?? "";
  const shared6 = editedShared6 ?? data?.sharedAddress6 ?? "";
  const gateway = editedGateway ?? data?.gateway ?? "";
  const gateway6 = editedGateway6 ?? data?.gateway6 ?? "";
  const allowAll = editedAllowAll ?? !data?.gatewayHostIds;
  // Only current hosts: the server refuses a choice that has left the site.
  const hostIds =
    editedHostIds ??
    data?.hosts.filter((host) => host.isGatewayHost).map((host) => host.agentId) ??
    [];
  const isRemoving = !gateway.trim();
  const isEdited = [
    editedType,
    editedNat64,
    editedPrefix,
    editedASNumber,
    editedGateway,
    editedGateway6,
    editedShared,
    editedShared6,
    editedAllowAll,
    editedHostIds,
  ].some((value) => value !== undefined);
  const isComplete =
    (nat64 === "off" || !!gateway6.trim() || (nat64 === "gateway" && type === "lan")) &&
    (allowAll || !!hostIds.length) &&
    (!isBGP || /^\d+$/.test(asNumber.trim())) &&
    (!isPeered || (!!shared.trim() && !gateway6.trim() === !shared6.trim()));
  const discardEdits = () => {
    setType(undefined);
    setNat64(undefined);
    setPrefix(undefined);
    setASNumber(undefined);
    setGateway(undefined);
    setGateway6(undefined);
    setShared(undefined);
    setShared6(undefined);
    setAllowAll(undefined);
    setHostIds(undefined);
  };

  return (
    <FormDialog
      open
      onOpenChange={(open) => {
        if (open) return;
        if (!staysOpen.current) return onClose();
        staysOpen.current = false;
        discardEdits();
      }}
      title="Uplink"
      description="Replaces the subnet and gateway in every agent's own configuration."
      info={`How the hosts at ${site.name} reach the outside network. Every host gets these settings.`}
      submitLabel="Save"
      disabled={!data || !isEdited || (isRemoving ? !!gateway6.trim() : !isComplete)}
      onSubmit={async () => {
        const saved = await sitesApi.updateUplink(
          site.id,
          isRemoving
            ? {}
            : {
                type,
                nat64: nat64 === "off" ? undefined : nat64,
                nat64Prefix: nat64 === "network" ? prefix.trim() || undefined : undefined,
                gateway: gateway.trim(),
                gateway6: gateway6.trim() || undefined,
                asNumber: isBGP ? Number(asNumber) : undefined,
                sharedAddress: isPeered ? shared.trim() : undefined,
                sharedAddress6: (isPeered && shared6.trim()) || undefined,
                gatewayHostIds: allowAll ? undefined : hostIds,
              }
        );
        staysOpen.current =
          !!saved.staticRoutes.length &&
          JSON.stringify(saved.staticRoutes) !== JSON.stringify(data?.staticRoutes);
        queryClient.setQueryData(queryKey, saved);
        // Site lists supply the NAT64 hint in the network form. Update only
        // this site, leaving other sites and their detail queries untouched.
        queryClient.setQueriesData<Site[]>({ queryKey: ["sites", {}] }, (sites) =>
          sites?.map((entry) =>
            entry.id === site.id ? { ...entry, nat64: saved.nat64 ?? "off" } : entry
          )
        );
        await Promise.all([
          queryClient.invalidateQueries({ queryKey, exact: true }),
          // A new gateway can move a project off the address it had.
          queryClient.invalidateQueries({ queryKey: ["sites", site.id, "uplink-addresses"] }),
          queryClient.invalidateQueries({ queryKey: ["networks"] }),
        ]);
      }}
      successMessage={isRemoving ? "Uplink settings removed" : "Uplink settings saved"}
      errorFallback="Failed to save the uplink settings"
    >
      {error && (
        <p role="alert" className="text-sm text-destructive">
          {errorMessage(error, "Failed to load the uplink settings")}
        </p>
      )}
      {data?.warnings.map((warning) => (
        <p key={warning} className="text-sm text-warning">
          {warning}
        </p>
      ))}
      {!!data?.staticRoutes.length && (
        <CopyableCode
          label="Static routes"
          value={data.staticRoutes
            .map((route) => `${route.destination} via ${route.nextHop}`)
            .join("\n")}
          copyLabel="Copy static routes"
          toastMessage="Static routes copied"
          hint="Add them to the router that your hosts use. Floating IPs can't be reached from outside until you do."
        />
      )}
      <Field
        id="uplink-type"
        label="Type"
        info={typeHints[type]}
      >
        <NativeSelect
          id="uplink-type"
          disabled={!data}
          value={type}
          onChange={(event) => setType(event.target.value as UplinkType)}
        >
          <option value="lan">Shared network</option>
          <option value="peered">Routed between hosts</option>
          <option value="bgp">Routed over BGP</option>
        </NativeSelect>
      </Field>
      {isBGP && (
        <Field
          id="uplink-as-number"
          label="AS number"
          info="All hosts of the site use this one. Your routers need a different one."
        >
          <Input
            id="uplink-as-number"
            className="font-mono"
            inputMode="numeric"
            placeholder="64512"
            value={asNumber}
            onChange={(event) => setASNumber(event.target.value)}
          />
        </Field>
      )}
      <Field
        id="uplink-gateway"
        label="IPv4 gateway"
        info={
          (type !== "lan"
            ? "An address in the site's floating IP range, with the range's prefix. Every host answers for it."
            : "The router on the outside network, with the network's prefix.") +
          " Empty leaves the uplink to each agent's own configuration."
        }
      >
        <Input
          id="uplink-gateway"
          className="font-mono"
          placeholder="192.168.1.1/24"
          disabled={!data}
          value={gateway}
          onChange={(event) => setGateway(event.target.value)}
        />
      </Field>
      <Field
        id="uplink-gateway6"
        label="IPv6 gateway (optional)"
        info="Without one, projects at this site can't reach the outside over IPv6."
      >
        <Input
          id="uplink-gateway6"
          className="font-mono"
          placeholder="2001:db8::1/64"
          disabled={!data}
          value={gateway6}
          onChange={(event) => setGateway6(event.target.value)}
        />
      </Field>
      <Field
        id="uplink-nat64"
        label="NAT64"
        info="Gives IPv6-only networks access to IPv4 destinations by name through the built-in resolver."
        hint={nat64 === "gateway"
          ? "Gateway hosts need IPv4 internet access. Routed sites also need an IPv6 gateway."
          : nat64 === "network" ? "Your network must translate the prefix over the IPv6 uplink." : undefined}
      >
        <NativeSelect
          id="uplink-nat64"
          disabled={!data}
          value={nat64}
          onChange={(event) => setNat64(event.target.value as typeof nat64)}
        >
          <option value="off">Off</option>
          <option value="gateway">On the gateway hosts</option>
          <option value="network">Provided by the network</option>
        </NativeSelect>
      </Field>
      {nat64 === "network" && (
        <Field id="uplink-nat64-prefix" label="NAT64 prefix">
          <Input id="uplink-nat64-prefix" className="font-mono" placeholder="64:ff9b::/96"
            value={prefix} onChange={(event) => setPrefix(event.target.value)} />
        </Field>
      )}
      {isPeered && (
        <>
          <Field
            id="uplink-shared"
            label="Shared IPv4 address"
            info="A free address on the hosts' own network. One host has it at a time, and another takes over if that host fails."
          >
            <Input
              id="uplink-shared"
              className="font-mono"
              placeholder="192.168.50.10"
              value={shared}
              onChange={(event) => setShared(event.target.value)}
            />
          </Field>
          {(!!gateway6.trim() || !!shared6.trim()) && (
            <Field
              id="uplink-shared6"
              label="Shared IPv6 address"
              hint="Needed along with an IPv6 gateway."
            >
              <Input
                id="uplink-shared6"
                className="font-mono"
                placeholder="2001:db8:50::10"
                value={shared6}
                onChange={(event) => setShared6(event.target.value)}
              />
            </Field>
          )}
        </>
      )}
      {!!data && !isRemoving && (
        <fieldset className="space-y-3">
          <legend className="mb-2 text-sm font-medium">Gateway hosts</legend>
          <CheckboxField
            id="uplink-allow-all"
            label="Allow every host"
            info="Each project's VMs without a floating IP reach the outside through one of these hosts. If it fails, the next one takes over."
            checked={allowAll}
            onCheckedChange={setAllowAll}
          />
          {!allowAll && (
            <div className="max-h-48 space-y-2 overflow-y-auto">
              {data.hosts.map((host) => (
                <CheckboxField
                  key={host.agentId}
                  id={`uplink-host-${host.agentId}`}
                  label={host.name}
                  hint={host.canCarryTraffic ? undefined : "Can't carry traffic right now"}
                  checked={hostIds.includes(host.agentId)}
                  onCheckedChange={(checked) =>
                    setHostIds(
                      checked
                        ? [...hostIds, host.agentId]
                        : hostIds.filter((id) => id !== host.agentId)
                    )
                  }
                />
              ))}
            </div>
          )}
        </fieldset>
      )}
      {!!data?.projectGateways.length && (
        <section aria-labelledby="uplink-current-gateways">
          <h3 id="uplink-current-gateways" className="mb-2 text-sm font-medium">
            Current gateways
          </h3>
          <dl className="max-h-48 space-y-1 overflow-y-auto text-sm">
            {data.projectGateways.map((gateway) => (
              <div key={gateway.projectId} className="flex justify-between gap-4">
                <dt className="truncate text-muted-foreground">{gateway.projectName}</dt>
                <dd className="truncate">{gateway.hostName ?? "None"}</dd>
              </div>
            ))}
          </dl>
        </section>
      )}
    </FormDialog>
  );
}
