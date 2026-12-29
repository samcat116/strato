"use client";

import { useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { toast } from "sonner";

import { Button } from "@/components/ui/button";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import {
  objectStorageGatewaysApi,
  type ObjectStorageGateway,
} from "@/lib/api/object-storage";
import { errorMessage } from "@/lib/errors";
import { formatRelative } from "@/lib/format-time";
import { objectStorageGatewayQuery } from "@/lib/hooks/use-object-storage";
import { confirmAction } from "@/providers/confirmation-provider";
import type { Site } from "@/types/api";
import { GatewayHealthBadge } from "./status-badge";

/** Registers a Ceph Object Gateway for a site, or shows and changes the one it has. */
export function GatewayDialog({ site, onClose }: { site: Site; onClose: () => void }) {
  const queryClient = useQueryClient();
  const { queryKey, queryFn } = objectStorageGatewayQuery(site.id);
  const { data: gateway, error } = useQuery({ queryKey, queryFn, refetchInterval: 5_000 });
  // Undefined until typed in, so the fields show what the site has.
  const [draft, setDraft] = useState<
    Partial<Record<"endpoint" | "adminEndpoint" | "caCertificates" | "accessKey", string>>
  >({});
  const [secretKey, setSecretKey] = useState("");
  const isLoaded = gateway !== undefined;
  const current = {
    endpoint: gateway?.endpoint ?? "",
    // The server fills this in when it is the same address.
    adminEndpoint:
      gateway && gateway.adminEndpoint !== gateway.endpoint ? gateway.adminEndpoint : "",
    caCertificates: gateway?.caCertificates ?? "",
    accessKey: gateway?.accessKey ?? "",
  };
  const values = { ...current, ...draft };
  const keyNeedsSecret = !secretKey && values.accessKey.trim() !== current.accessKey;
  const refresh = () => queryClient.invalidateQueries({ queryKey });

  const remove = useMutation({
    mutationFn: () => objectStorageGatewaysApi.remove(site.id),
    onSuccess: () => {
      toast.success("S3 gateway removed");
      void refresh();
      onClose();
    },
    onError: (failure) => toast.error(errorMessage(failure, "Failed to remove the S3 gateway")),
  });
  const confirmRemoval = async () => {
    const confirmed = await confirmAction({
      title: "Remove S3 gateway",
      description: `Make Strato forget the S3 gateway of ${site.name}? The gateway and what it stores stay as they are. Projects have to release their space first.`,
      confirmLabel: "Remove",
    });
    if (confirmed) remove.mutate();
  };

  const input = (
    key: keyof typeof values,
    label: string,
    placeholder: string,
    more: { info?: string; required?: boolean } = {}
  ) => (
    <Field id={`gateway-${key}`} label={label} info={more.info}>
      <Input
        id={`gateway-${key}`}
        className="font-mono"
        placeholder={placeholder}
        value={values[key]}
        onChange={(event) => setDraft((last) => ({ ...last, [key]: event.target.value }))}
        disabled={!isLoaded}
        required={more.required}
        autoComplete="off"
      />
    </Field>
  );

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title="S3 Gateway"
      info={`A Ceph Object Gateway (19.2 or later) that you run. Projects at ${site.name} can then reserve space on it and create buckets.`}
      submitLabel={gateway ? "Save Changes" : "Register Gateway"}
      disabled={!isLoaded || remove.isPending || keyNeedsSecret}
      onSubmit={async () => {
        await objectStorageGatewaysApi.save(site.id, {
          endpoint: values.endpoint.trim(),
          adminEndpoint: values.adminEndpoint.trim() || undefined,
          caCertificates: values.caCertificates.trim() || undefined,
          accessKey: values.accessKey.trim(),
          secretKey: secretKey || undefined,
        });
        await refresh();
      }}
      successMessage="S3 gateway saved"
      errorFallback="Failed to save the S3 gateway"
      size="lg"
    >
      {error && (
        <p role="alert" className="text-sm text-destructive">
          {errorMessage(error, "Failed to load the S3 gateway")}
        </p>
      )}
      {gateway && <GatewayState gateway={gateway} />}
      <div className="grid gap-4 sm:grid-cols-2">
        {input("endpoint", "Endpoint", "https://s3.example.com", {
          info: "The URL that S3 clients use. The gateway must know the host as its own name (rgw_dns_name).",
          required: true,
        })}
        {input("adminEndpoint", "Admin endpoint (optional)", "https://rgw.internal:7443", {
          info: "Where the site's agents reach the gateway, if that is another address.",
        })}
        {input("accessKey", "Administrator's access key", "", {
          info: "Of a gateway user with the capabilities accounts=*, buckets=read, info=read and users=*.",
          required: true,
        })}
        <Field
          id="gateway-secretKey"
          label="Administrator's secret key"
          hint={
            gateway && !keyNeedsSecret ? "Empty keeps the stored one." : undefined
          }
          info="Stored encrypted and never shown again. The agent that manages the gateway gets it, so whoever controls that host can control the gateway."
        >
          <Input
            id="gateway-secretKey"
            type="password"
            className="font-mono"
            value={secretKey}
            onChange={(event) => setSecretKey(event.target.value)}
            disabled={!isLoaded}
            required={!gateway || keyNeedsSecret}
            autoComplete="new-password"
          />
        </Field>
      </div>
      <Field
        id="gateway-ca"
        label="CA certificates (optional)"
        info="In PEM form, if a private authority signed the gateway's certificate."
      >
        <Textarea
          id="gateway-ca"
          className="font-mono text-xs"
          rows={3}
          value={values.caCertificates}
          onChange={(event) =>
            setDraft((last) => ({ ...last, caCertificates: event.target.value }))
          }
          disabled={!isLoaded}
        />
      </Field>
      {gateway && (
        <Button
          type="button"
          variant="outline"
          size="sm"
          className="text-destructive"
          disabled={remove.isPending}
          onClick={() => void confirmRemoval()}
        >
          Remove Gateway
        </Button>
      )}
    </FormDialog>
  );
}

function GatewayState({ gateway }: { gateway: ObjectStorageGateway }) {
  const problem = gateway.managingAgentIssue ?? gateway.lastError;
  return (
    <div className="space-y-1 rounded-lg border p-3 text-sm">
      <div className="flex flex-wrap items-center gap-2">
        <GatewayHealthBadge health={gateway.health} />
        <span className="text-muted-foreground">
          {[
            gateway.release && `Ceph ${gateway.release}`,
            gateway.observedAt && `checked ${formatRelative(gateway.observedAt)}`,
          ]
            .filter(Boolean)
            .join(", ") || "An agent checks it within a minute."}
        </span>
      </div>
      {problem && <p className="text-destructive">{problem}</p>}
    </div>
  );
}
