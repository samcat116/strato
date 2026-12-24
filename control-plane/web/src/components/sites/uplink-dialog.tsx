"use client";

import { useState } from "react";
import { useQuery, useQueryClient } from "@tanstack/react-query";

import { CheckboxField } from "@/components/ui/checkbox-field";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { sitesApi } from "@/lib/api/sites";
import { errorMessage } from "@/lib/errors";
import type { Site } from "@/types/api";

/** How a site's hosts reach the outside network. */
export function UplinkDialog({ site, onClose }: { site: Site; onClose: () => void }) {
  const queryClient = useQueryClient();
  const queryKey = ["sites", site.id, "uplink"];
  const { data, error } = useQuery({
    queryKey,
    queryFn: ({ signal }) => sitesApi.getUplink(site.id, signal),
  });
  // Undefined until edited, so the fields show what the site has.
  const [editedGateway, setGateway] = useState<string>();
  const [editedGateway6, setGateway6] = useState<string>();
  const [editedAllowAll, setAllowAll] = useState<boolean>();
  const [editedHostIds, setHostIds] = useState<string[]>();

  const gateway = editedGateway ?? data?.gateway ?? "";
  const gateway6 = editedGateway6 ?? data?.gateway6 ?? "";
  const allowAll = editedAllowAll ?? !data?.gatewayHostIds;
  // Only current hosts: the server refuses a choice that has left the site.
  const hostIds =
    editedHostIds ??
    data?.hosts.filter((host) => host.isGatewayHost).map((host) => host.agentId) ??
    [];
  const isRemoving = !gateway.trim();
  const isEdited = [editedGateway, editedGateway6, editedAllowAll, editedHostIds].some(
    (value) => value !== undefined
  );

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title="Uplink"
      description={`How the hosts at ${site.name} reach the outside network. Every host gets these settings, and they replace the subnet and gateway in each agent's own configuration.`}
      submitLabel="Save"
      disabled={
        !data || !isEdited || (isRemoving ? !!gateway6.trim() : !allowAll && !hostIds.length)
      }
      onSubmit={async () => {
        await sitesApi.updateUplink(
          site.id,
          isRemoving
            ? {}
            : {
                type: "lan",
                gateway: gateway.trim(),
                gateway6: gateway6.trim() || undefined,
                gatewayHostIds: allowAll ? undefined : hostIds,
              }
        );
        await Promise.all([
          queryClient.invalidateQueries({ queryKey }),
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
      <Field
        id="uplink-gateway"
        label="IPv4 gateway"
        hint="The router on the outside network, with the network's prefix. Empty leaves the uplink to each agent's own configuration."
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
        hint="Without one, projects at this site can't reach the outside over IPv6."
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
      {!!data && !isRemoving && (
        <fieldset className="space-y-3">
          <legend className="mb-2 text-sm font-medium">Gateway hosts</legend>
          <CheckboxField
            id="uplink-allow-all"
            label="Allow every host"
            hint="Each project's VMs without a floating IP reach the outside through one of these hosts. If it fails, the next one takes over."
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
