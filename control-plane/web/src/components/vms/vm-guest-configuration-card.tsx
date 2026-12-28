"use client";

import { useState } from "react";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { Field } from "@/components/ui/field";
import { FormDialogFrame } from "@/components/ui/form-dialog";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Textarea } from "@/components/ui/textarea";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import { vmsApi } from "@/lib/api/vms";
import type { GuestConfig, VM } from "@/types/api";
import { formatDateTime } from "@/lib/format-time";

const emptyConfig: GuestConfig = { packages: [], files: [], services: [], sysctls: [] };

export function VMGuestConfigurationCard({ vm }: { vm: VM }) {
  const { permissions } = usePermissions([
    { key: "configure", action: "vm:configureGuest", node: { type: "virtual_machine", id: vm.id } },
  ]);
  const queryClient = useQueryClient();
  const config = useQuery({
    queryKey: ["vm-guest-config", vm.id],
    queryFn: ({ signal }) => vmsApi.guestConfiguration(vm.id, signal),
    enabled: permissions.configure,
    refetchInterval: 5000,
  });
  const mutation = useAcceptedMutation();
  const [open, setOpen] = useState(false);
  const [text, setText] = useState("");
  const [error, setError] = useState<string | null>(null);
  const desired = config.data?.guestConfig;

  function beginEdit() {
    setText(JSON.stringify(desired ?? emptyConfig, null, 2));
    setError(null);
    setOpen(true);
  }

  function refresh() {
    void queryClient.invalidateQueries({ queryKey: ["vm-guest-config", vm.id] });
    void queryClient.invalidateQueries({ queryKey: ["vms", vm.id] });
    setOpen(false);
  }

  async function submit() {
    setError(null);
    let guestConfig: GuestConfig | null;
    try {
      guestConfig = JSON.parse(text) as GuestConfig | null;
    } catch {
      setError("Enter valid JSON. Packages, files, services and sysctls arrays are required.");
      return;
    }
    // Preserve the exact body on ambiguous retries. Do not copy it into toast
    // text or logs; file contents are visible only inside the privileged editor.
    const body = { guestConfig };
    await replace(body);
  }

  async function replace(body: { guestConfig: GuestConfig | null; retry?: boolean }) {
    await mutation.run({
      intentKey: `PUT:/api/vms/${vm.id}/guest-config:${JSON.stringify(body)}`,
      request: (key) => vmsApi.replaceGuestConfiguration(vm.id, body, key),
      watch: { kind: "guest_config", resourceKind: "virtual_machine", resourceName: vm.name },
      errorMessage: "Unable to update guest configuration",
      onSuccess: refresh,
      onUnchanged: refresh,
      onError: (message) => { setError(message); return true; },
    });
  }

  return <Card>
    <CardHeader className="flex flex-row justify-between items-center">
      <CardTitle>Guest configuration</CardTitle>
      {permissions.configure && <Button variant="outline" onClick={beginEdit}
        disabled={!vm.guestAgentEnabled || !config.data || mutation.isLoading}>Edit Configuration</Button>}
      {permissions.configure && config.data?.status === "failed" && <Button
        disabled={mutation.isLoading} onClick={() => {
          setError(null);
          void replace({ guestConfig: desired ?? null, retry: true });
        }}>Retry Failed Generation</Button>}
    </CardHeader>
    <CardContent className="space-y-3">
      {!vm.guestAgentEnabled && <p>The guest agent was not enabled for this VM.</p>}
      {!permissions.configure && <p>A deliberate guest-configuration grant is required to read or edit desired configuration.</p>}
      {config.isLoading && permissions.configure && <p>Loading desired configuration…</p>}
      {config.isError && <p role="alert">Unable to load desired configuration.</p>}
      {permissions.configure && config.data && <>
        <p>Desired generation {config.data.desiredGeneration}</p>
        <p>Guest configuration: {config.data.status}</p>
        {config.data.observedGeneration != null && <p>Observed generation {config.data.observedGeneration}</p>}
        {config.data.reportReceivedAt && <p>Report received {formatDateTime(config.data.reportReceivedAt)}</p>}
        {config.data.failureGeneration != null && config.data.failureGeneration !== config.data.desiredGeneration &&
          <p>Previous failure belongs to generation {config.data.failureGeneration}.</p>}
        {config.data.error && <p role="alert">{config.data.error}</p>}
        {!desired && <p>No guest items are managed.</p>}
        {(config.data.items ?? []).length > 0 && <table className="w-full text-sm text-left">
          <thead><tr><th>Item</th><th>Desired</th><th>Observed</th><th>State</th></tr></thead>
          <tbody>{config.data.items.map((item) => <tr key={`${item.section}:${item.identity}`}>
            <td className="break-all">{item.section}: {item.identity}</td>
            <td className="break-all">{item.desired}</td><td className="break-all">{item.observed ?? "Unknown"}</td>
            <td>{item.state}{item.error && <p>{item.error}</p>}</td>
          </tr>)}</tbody>
        </table>}
        {config.data.status === "deferred" && <p>Guest changes are deferred until this VM is running.</p>}
        {config.data.status === "stale" && <p>Retained observations are stale; they do not prove this generation converged.</p>}
        {config.data.status === "unavailable" && <p>Guest or node is unreachable. Last-known facts are not current proof.</p>}
        {(config.data.status === "pending" || !config.data.status) && <p>Awaiting current guest read-back. Desired state does not imply convergence.</p>}
      </>}
      {error && !open && <p role="alert">{error}</p>}
      <FormDialogFrame
        open={permissions.configure && open}
        onOpenChange={setOpen}
        size="lg"
        title="Edit desired guest configuration"
        info="Use packages, files, services and sysctls arrays. Services control boot enablement. Null and empty arrays count as removed entries."
        submitLabel="Save Desired Configuration"
        isPending={mutation.isLoading}
        onSubmit={() => void submit()}
      >
        <Field
          id="guest-config-json"
          label="Configuration JSON"
          hint="Removing an entry ends its management but doesn't undo its changes in the guest."
        >
          <Textarea
            id="guest-config-json"
            value={text}
            onChange={(event) => setText(event.target.value)}
            spellCheck={false}
            className="min-h-64 font-mono"
          />
        </Field>
        {error && (
          <p role="alert" className="text-sm text-destructive">
            {error}
          </p>
        )}
      </FormDialogFrame>
    </CardContent>
  </Card>;
}
