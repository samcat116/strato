"use client";

import { useState } from "react";
import { Pencil, Trash2 } from "lucide-react";

import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { RowAction } from "@/components/ui/row-action";
import {
  loadBalancersApi,
  type LoadBalancer,
  type LoadBalancerListener,
} from "@/lib/api/platform-services";
import { usePermissions, useWorkMutation } from "@/lib/hooks";
import { confirmAction } from "@/providers/confirmation-provider";
import type { VM } from "@/types/api";
import { BackendHealthBadge } from "./load-balancer-status-badge";

const IP_ADDRESS = "ip";

type Backend = LoadBalancer["backends"][number];

function backendLabel(backend: Backend, vms: VM[]): string {
  const vm = vms.find((candidate) => candidate.id === backend.vmId);
  if (vm) return backend.ipAddress ? `${vm.name} (${backend.ipAddress})` : vm.name;
  return backend.ipAddress ?? backend.vmId ?? "Unavailable";
}

interface LoadBalancerTargetsDialogProps {
  loadBalancer: LoadBalancer;
  /** VMs in the load balancer's project, offered as backends. */
  vms: VM[];
  onClose: () => void;
  onChanged: () => void;
}

/** Lists and edits what a load balancer listens on and where it sends traffic. */
export function LoadBalancerTargetsDialog({
  loadBalancer,
  vms,
  onClose,
  onChanged,
}: LoadBalancerTargetsDialogProps) {
  const [editing, setEditing] = useState<LoadBalancerListener | null>(null);
  const [port, setPort] = useState("");
  const [backendPort, setBackendPort] = useState("");
  const [target, setTarget] = useState("");
  const [nicIndex, setNicIndex] = useState("");
  const [ipAddress, setIPAddress] = useState("");

  const { permissions } = usePermissions([
    {
      key: "update",
      action: "loadbalancer:update",
      node: { type: "load_balancer", id: loadBalancer.id },
    },
  ]);
  const canUpdate = permissions.update;

  const resetListener = () => {
    setEditing(null);
    setPort("");
    setBackendPort("");
  };
  const listenerMutation = useWorkMutation({
    onSuccess: () => {
      resetListener();
      onChanged();
    },
    successMessage: "Listeners updated",
  });
  const backendMutation = useWorkMutation({
    onSuccess: () => {
      setTarget("");
      setNicIndex("");
      setIPAddress("");
      onChanged();
    },
    successMessage: "Backends updated",
  });

  const selectedVM = vms.find((vm) => vm.id === target);
  // Backends are IPv4 only, so an interface without one can't be a target.
  const interfaces = (selectedVM?.networkInterfaces ?? []).filter((nic) =>
    nic.addresses.some((address) => address.family === "ipv4")
  );

  const startEditing = (listener: LoadBalancerListener) => {
    setEditing(listener);
    setPort(String(listener.port));
    setBackendPort(String(listener.backendPort));
  };

  return (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      <DialogContent className="max-h-[90vh] overflow-y-auto sm:max-w-2xl">
        <DialogHeader>
          <DialogTitle>{loadBalancer.name}</DialogTitle>
          <DialogDescription>
            Traffic to {loadBalancer.vip} on a listener&apos;s port goes to the
            backend port on every healthy backend.
          </DialogDescription>
        </DialogHeader>

        <section aria-labelledby="lb-listeners" className="space-y-3">
          <h3 id="lb-listeners" className="text-sm font-medium">
            Listeners ({loadBalancer.listeners.length})
          </h3>
          <div className="divide-y rounded-lg border">
            {loadBalancer.listeners.map((listener) => (
              <div
                key={listener.id}
                className="flex items-center justify-between px-3 py-2 text-sm"
              >
                <span className="font-mono">
                  {loadBalancer.protocol.toUpperCase()} {listener.port} to{" "}
                  {listener.backendPort}
                </span>
                {canUpdate && (
                  <span>
                    <RowAction
                      icon={Pencil}
                      label={`Edit listener on port ${listener.port}`}
                      title="Edit listener"
                      onClick={() => startEditing(listener)}
                    />
                    <RowAction
                      icon={Trash2}
                      destructive
                      label={`Delete listener on port ${listener.port}`}
                      title="Delete listener"
                      disabled={listenerMutation.isPending}
                      onClick={async () => {
                        const confirmed = await confirmAction({
                          title: "Delete listener",
                          description: `Stop accepting traffic on port ${listener.port}?`,
                          confirmLabel: "Delete",
                        });
                        if (confirmed) {
                          listenerMutation.mutate(() =>
                            loadBalancersApi.deleteListener(
                              loadBalancer.id,
                              listener.id
                            )
                          );
                        }
                      }}
                    />
                  </span>
                )}
              </div>
            ))}
            {loadBalancer.listeners.length === 0 && (
              <p className="p-3 text-sm text-muted-foreground">
                No listeners, so this load balancer accepts no traffic yet.
              </p>
            )}
          </div>
          {canUpdate && (
            <form
              className="grid items-end gap-3 sm:grid-cols-[1fr_1fr_auto]"
              onSubmit={(event) => {
                event.preventDefault();
                listenerMutation.mutate(() =>
                  editing
                    ? loadBalancersApi.updateListener(
                        loadBalancer.id,
                        editing.id,
                        Number(port),
                        Number(backendPort)
                      )
                    : loadBalancersApi.addListener(
                        loadBalancer.id,
                        Number(port),
                        Number(backendPort)
                      )
                );
              }}
            >
              <Field id="listener-port" label="Listen on port">
                <Input
                  id="listener-port"
                  type="number"
                  min={1}
                  max={65535}
                  placeholder="443"
                  value={port}
                  onChange={(event) => setPort(event.target.value)}
                  required
                />
              </Field>
              <Field id="listener-backend-port" label="Backend port">
                <Input
                  id="listener-backend-port"
                  type="number"
                  min={1}
                  max={65535}
                  placeholder="8443"
                  value={backendPort}
                  onChange={(event) => setBackendPort(event.target.value)}
                  required
                />
              </Field>
              <div className="flex gap-2">
                {editing && (
                  <Button type="button" variant="outline" onClick={resetListener}>
                    Cancel
                  </Button>
                )}
                <Button type="submit" disabled={listenerMutation.isPending}>
                  {editing ? "Save Listener" : "Add Listener"}
                </Button>
              </div>
            </form>
          )}
        </section>

        <section aria-labelledby="lb-backends" className="space-y-3">
          <h3 id="lb-backends" className="text-sm font-medium">
            Backends ({loadBalancer.backends.length})
          </h3>
          <div className="divide-y rounded-lg border">
            {loadBalancer.backends.map((backend) => {
              const label = backendLabel(backend, vms);
              return (
                <div
                  key={backend.id}
                  className="flex items-center justify-between gap-3 px-3 py-2 text-sm"
                >
                  <span className="min-w-0 truncate">{label}</span>
                  <span className="flex shrink-0 items-center gap-2">
                    {loadBalancer.healthCheck.enabled && (
                      <BackendHealthBadge status={backend.healthStatus} />
                    )}
                    {canUpdate && (
                      <RowAction
                        icon={Trash2}
                        destructive
                        label={`Remove backend ${label}`}
                        title="Remove backend"
                        disabled={backendMutation.isPending}
                        onClick={async () => {
                          const confirmed = await confirmAction({
                            title: "Remove backend",
                            description: `Stop sending traffic to ${label}?`,
                            confirmLabel: "Remove",
                          });
                          if (confirmed) {
                            backendMutation.mutate(() =>
                              loadBalancersApi.deleteBackend(
                                loadBalancer.id,
                                backend.id
                              )
                            );
                          }
                        }}
                      />
                    )}
                  </span>
                </div>
              );
            })}
            {loadBalancer.backends.length === 0 && (
              <p className="p-3 text-sm text-muted-foreground">
                No backends to send traffic to yet.
              </p>
            )}
          </div>
          {canUpdate && (
            <form
              className="grid items-end gap-3 sm:grid-cols-[1fr_1fr_auto]"
              onSubmit={(event) => {
                event.preventDefault();
                backendMutation.mutate(() =>
                  loadBalancersApi.addBackend(
                    loadBalancer.id,
                    target === IP_ADDRESS
                      ? { ipAddress: ipAddress.trim() }
                      : { vmId: target, nicIndex: Number(nicIndex) }
                  )
                );
              }}
            >
              <Field id="backend-target" label="Backend">
                <NativeSelect
                  id="backend-target"
                  value={target}
                  onChange={(event) => {
                    const next = event.target.value;
                    setTarget(next);
                    const first = vms
                      .find((vm) => vm.id === next)
                      ?.networkInterfaces?.find((nic) =>
                        nic.addresses.some(
                          (address) => address.family === "ipv4"
                        )
                      );
                    setNicIndex(first ? String(first.orderIndex) : "");
                  }}
                  required
                >
                  <option value="">Select a backend</option>
                  <option value={IP_ADDRESS}>IP address…</option>
                  <optgroup label="Virtual machines">
                    {vms.map((vm) => (
                      <option key={vm.id} value={vm.id}>
                        {vm.name}
                      </option>
                    ))}
                  </optgroup>
                </NativeSelect>
              </Field>
              {target === IP_ADDRESS ? (
                <Field id="backend-ip" label="IPv4 address">
                  <Input
                    id="backend-ip"
                    value={ipAddress}
                    onChange={(event) => setIPAddress(event.target.value)}
                    placeholder="10.0.0.25"
                    required
                  />
                </Field>
              ) : (
                <Field id="backend-nic" label="Interface">
                  <NativeSelect
                    id="backend-nic"
                    value={nicIndex}
                    onChange={(event) => setNicIndex(event.target.value)}
                    disabled={interfaces.length === 0}
                    required
                  >
                    {interfaces.length === 0 && (
                      <option value="">
                        {selectedVM ? "No IPv4 interface" : "Select a VM first"}
                      </option>
                    )}
                    {interfaces.map((nic) => (
                      <option key={nic.orderIndex} value={nic.orderIndex}>
                        {nic.deviceName} (
                        {
                          nic.addresses.find(
                            (address) => address.family === "ipv4"
                          )?.address
                        }
                        )
                      </option>
                    ))}
                  </NativeSelect>
                </Field>
              )}
              <Button
                type="submit"
                disabled={
                  backendMutation.isPending ||
                  !target ||
                  (target !== IP_ADDRESS && !nicIndex)
                }
              >
                Add Backend
              </Button>
            </form>
          )}
        </section>
      </DialogContent>
    </Dialog>
  );
}
