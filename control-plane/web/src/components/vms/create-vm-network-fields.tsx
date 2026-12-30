"use client";

import type { Dispatch, SetStateAction } from "react";
import { Plus, Trash2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import { WithInfo } from "@/components/ui/info-tip";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { NativeSelect } from "@/components/ui/native-select";
import {
  createNetworkInterfaceDraft,
  type VMNetworkInterfaceDraft,
} from "@/lib/vm-create-form";
import { networkLabel } from "@/lib/network-label";
import {
  MAX_SECURITY_GROUPS_PER_NIC,
  type Network,
  type SecurityGroup,
} from "@/types/api";

export type NICRow = VMNetworkInterfaceDraft;
export const initialNIC = createNetworkInterfaceDraft;

interface VMNetworkInterfacesFieldsProps {
  isLoading: boolean;
  networkInterfaces: NICRow[];
  setNetworkInterfaces: Dispatch<SetStateAction<NICRow[]>>;
  networks: Network[];
  securityGroups: SecurityGroup[];
  securityGroupsFailed: boolean;
  nativeNAT?: boolean;
}

export function VMNetworkInterfacesFields({
  isLoading,
  networkInterfaces,
  setNetworkInterfaces,
  networks,
  securityGroups,
  securityGroupsFailed,
  nativeNAT = false,
}: VMNetworkInterfacesFieldsProps) {
  const updateNIC = (key: string, update: Partial<NICRow>) => {
    setNetworkInterfaces((rows) =>
      rows.map((row) => (row.key === key ? { ...row, ...update } : row))
    );
  };

  const toggleSecurityGroup = (key: string, id: string) => {
    setNetworkInterfaces((rows) =>
      rows.map((row) =>
        row.key !== key
          ? row
          : {
              ...row,
              securityGroupIds: row.securityGroupIds.includes(id)
                ? row.securityGroupIds.filter((groupId) => groupId !== id)
                : [...row.securityGroupIds, id],
            }
      )
    );
  };

  return (
    <>
      {nativeNAT && (
        <p className="text-xs text-muted-foreground">
          Apple Virtualization uses DHCP behind outbound NAT. The network you
          select only decides the site. Managed addresses, DNS names and
          security groups don&apos;t work.
        </p>
      )}
      <div className="space-y-3">
        <div className="flex items-center justify-between gap-3">
          <WithInfo
            label="Network interfaces"
            info="Up to eight interfaces. You can use a network more than once."
          >
            <Label className="text-foreground">Network interfaces</Label>
          </WithInfo>
          <Button
            type="button"
            size="sm"
            variant="outline"
            disabled={isLoading || networkInterfaces.length >= 8}
            onClick={() =>
              setNetworkInterfaces((rows) => [
                ...rows,
                {
                  ...initialNIC(),
                  key: crypto.randomUUID(),
                },
              ])
            }
          >
            <Plus className="h-4 w-4" /> Add NIC
          </Button>
        </div>
      
        {networkInterfaces.map((nic, index) => (
          <div
            key={nic.key}
            className="space-y-3 rounded-md border border-border p-3"
          >
            <div className="grid grid-cols-[1fr_auto] items-end gap-3 sm:grid-cols-[1fr_10rem_auto]">
              <div className="space-y-2">
                <Label htmlFor={`network-${nic.key}`}>
                  Network
                  <span className="font-mono text-xs font-normal text-muted-foreground">
                    net{index}
                  </span>
                </Label>
                <NativeSelect
                  id={`network-${nic.key}`}
                  value={nic.networkId}
                  onChange={(event) =>
                    updateNIC(nic.key, { networkId: event.target.value })
                  }
                  disabled={isLoading || networks.length === 0}
                >
                  <option value="" disabled>Select a network</option>
                  {networks.filter((network) => network.id).map((network) => (
                    <option key={network.id} value={network.id!}>
                      {networkLabel(network)}
                    </option>
                  ))}
                </NativeSelect>
              </div>
              <div className="order-last col-span-2 space-y-2 sm:order-none sm:col-span-1">
                <Label htmlFor={`mtu-${nic.key}`}>MTU (optional)</Label>
                <Input
                  id={`mtu-${nic.key}`}
                  type="number"
                  min="68"
                  max="65535"
                  placeholder="Network default"
                  value={nic.mtu}
                  onChange={(event) =>
                    updateNIC(nic.key, { mtu: event.target.value })
                  }
                  disabled={isLoading}
                />
              </div>
              <Button
                type="button"
                size="icon"
                variant="ghost"
                aria-label={`Remove net${index}`}
                disabled={isLoading || networkInterfaces.length === 1}
                onClick={() =>
                  setNetworkInterfaces((rows) =>
                    rows.filter((row) => row.key !== nic.key)
                  )
                }
              >
                <Trash2 className="h-4 w-4 text-destructive" />
              </Button>
            </div>
            {!nativeNAT && securityGroups.length > 0 && (
              <fieldset className="space-y-2">
                <legend className="text-sm font-medium">Security groups</legend>
                <div className="grid gap-x-3 gap-y-1.5 sm:grid-cols-3">
                  {securityGroups.map((group) => {
                    const checked = nic.securityGroupIds.includes(group.id);
                    const atLimit =
                      !checked &&
                      nic.securityGroupIds.length >= MAX_SECURITY_GROUPS_PER_NIC;
                    return (
                      <label key={group.id} className="flex min-w-0 items-center gap-2 text-sm">
                        <input
                          type="checkbox"
                          checked={checked}
                          onChange={() => toggleSecurityGroup(nic.key, group.id)}
                          disabled={isLoading || atLimit}
                          className="size-4 shrink-0 accent-primary"
                        />
                        <span className="truncate">{group.name}</span>
                      </label>
                    );
                  })}
                </div>
                <p className="text-xs text-muted-foreground">
                  If you choose none, it gets the default group.
                </p>
              </fieldset>
            )}
          </div>
        ))}
        {networks.length === 0 && (
          <p className="text-xs text-muted-foreground">
            This project has no networks yet. Create one before adding a VM.
          </p>
        )}
      </div>
      {!nativeNAT && securityGroupsFailed && (
        // A failed fetch must not read as "this project has no groups":
        // the VM would silently land on the default group only.
        <p className="text-xs text-destructive">
          Failed to load security groups — the VM will use the
          project&apos;s default group. Retry from the Security Groups
          page.
        </p>
      )}
    </>
  );
}
