"use client";

import { useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { toast } from "sonner";

import { Button } from "@/components/ui/button";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { WithInfo } from "@/components/ui/info-tip";
import { Input } from "@/components/ui/input";
import { sitesApi } from "@/lib/api/sites";
import { errorMessage } from "@/lib/errors";
import type { Site } from "@/types/api";

/** The range a site's project routers get their uplink addresses from. */
export function UplinkAddressesDialog({
  site,
  onClose,
}: {
  site: Site;
  onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const queryKey = ["sites", site.id, "uplink-addresses"];
  const { data, error } = useQuery({
    queryKey,
    queryFn: ({ signal }) => sitesApi.getUplinkAddresses(site.id, signal),
    refetchInterval: ({ state }) =>
      state.data?.addresses.some((assigned) => assigned.uplinkSwitch === "moving") ? 3000 : false,
  });
  const move = useMutation({
    mutationFn: () => sitesApi.moveToUplinkSwitch(site.id),
    onSuccess: (moving) => queryClient.setQueryData(queryKey, moving),
    onError: (error) => toast.error(errorMessage(error, "Failed to move the projects")),
  });
  const isOnOwnSwitch = data?.addresses.some((assigned) => assigned.uplinkSwitch === "own");
  // Undefined until typed in, so the fields show what the site has.
  const [cidr, setCidr] = useState<string>();
  const [cidr6, setCidr6] = useState<string>();
  const range = (cidr ?? data?.cidr ?? "").trim();
  const range6 = (cidr6 ?? data?.cidr6 ?? "").trim();
  const isChanged =
    data !== undefined &&
    (range !== (data.cidr ?? "") || range6 !== (data.cidr6 ?? ""));

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title="Uplink Addresses"
      info={`Each project at ${site.name} with external access needs its own address on the provider network. Set aside a range that nothing else there uses.`}
      submitLabel="Save"
      disabled={!isChanged}
      onSubmit={async () => {
        await sitesApi.updateUplinkAddresses(site.id, {
          cidr: range || undefined,
          cidr6: range6 || undefined,
        });
        await Promise.all([
          queryClient.invalidateQueries({ queryKey }),
          queryClient.invalidateQueries({ queryKey: ["networks"] }),
        ]);
      }}
      successMessage="Uplink addresses saved"
      errorFallback="Failed to save uplink addresses"
    >
      {error && (
        <p role="alert" className="text-sm text-destructive">
          {errorMessage(error, "Failed to load uplink addresses")}
        </p>
      )}
      {data?.warning && <p className="text-sm text-warning">{data.warning}</p>}
      <Field
        id="uplink-cidr"
        label="IPv4 range"
        info="Part of the gateway's subnet, from the site's uplink or the agents' configuration. Empty means that all projects share one address."
      >
        <Input
          id="uplink-cidr"
          className="font-mono"
          placeholder="192.168.1.208/28"
          disabled={!data}
          value={cidr ?? data?.cidr ?? ""}
          onChange={(event) => setCidr(event.target.value)}
        />
      </Field>
      <Field
        id="uplink-cidr6"
        label="IPv6 range (optional)"
        info="Set this too if the site has an IPv6 gateway."
      >
        <Input
          id="uplink-cidr6"
          className="font-mono"
          placeholder="2001:db8::d0/124"
          disabled={!data}
          value={cidr6 ?? data?.cidr6 ?? ""}
          onChange={(event) => setCidr6(event.target.value)}
        />
      </Field>
      {!!data?.addresses.length && (
        <div className="space-y-2">
          <WithInfo
            label="Assigned"
            info="Use a project's address as the next hop for static routes to its private subnets."
          >
            <p className="text-sm font-medium">Assigned</p>
          </WithInfo>
          <ul className="max-h-48 space-y-1 overflow-y-auto text-sm">
            {data.addresses.map((assigned) => (
              <li key={assigned.projectId}>
                <div className="flex justify-between gap-4">
                  <span className="truncate">{assigned.projectName}</span>
                  <span className="text-right font-mono text-xs text-muted-foreground">
                    {[assigned.address, assigned.address6].filter(Boolean).join(", ")}
                  </span>
                </div>
                {assigned.uplinkSwitch === "own" && (
                  <p className="text-xs text-muted-foreground">On its own switch</p>
                )}
                {assigned.uplinkSwitch === "moving" && (
                  <p className="text-xs text-muted-foreground">Moving to the shared switch…</p>
                )}
                {assigned.moveError && (
                  <p className="text-xs text-destructive">{assigned.moveError}</p>
                )}
              </li>
            ))}
          </ul>
          <p className="text-xs text-muted-foreground">
            Changing an address drops the project&apos;s open connections.
          </p>
        </div>
      )}
      {isOnOwnSwitch && (
        <div className="space-y-2">
          <WithInfo
            label="Shared uplink switch"
            info="Projects from before this site had a shared switch still use one of their own. They move one at a time and keep their addresses. A project that stops answering moves back."
          >
            <p className="text-sm font-medium">Shared uplink switch</p>
          </WithInfo>
          <p className="text-xs text-muted-foreground">
            Traffic to and from outside stops for up to a second.
          </p>
          <Button
            type="button"
            variant="outline"
            size="sm"
            disabled={move.isPending || isChanged}
            onClick={() => move.mutate()}
          >
            Move to Shared Switch
          </Button>
        </div>
      )}
    </FormDialog>
  );
}
