"use client";

import {
  CircleHelp,
  Fingerprint,
  ShieldCheck,
  ShieldOff,
} from "lucide-react";
import { useEffect, useState } from "react";
import { Badge } from "@/components/ui/badge";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { CopyButton } from "@/components/ui/copy-button";
import type { VM } from "@/types/api";

/** What the VM's host knows of the identity daemon inside it. */
export function identityDaemonStatus(
  vm: Pick<VM, "guestIdentityEnabled" | "guestIdentityObservation"> & {
    status?: string;
  },
  now: number
): string {
  if (!vm.guestIdentityEnabled) return "Not installed";
  if (vm.status !== "Running") return "Not running";
  const observation = vm.guestIdentityObservation;
  const age = observation ? now - Date.parse(observation.checkedAt) : NaN;
  if (!Number.isFinite(age) || age < -5000 || age >= 90_000) return "Unknown";
  switch (observation?.daemon) {
    case "connected":
      return "Connected";
    case "absent":
      return "Not connected";
    case "incompatible":
      return "Incompatible";
    default:
      return "Unknown";
  }
}

const identityDaemonHints: Record<string, string> = {
  "Not installed":
    "Programs in this VM have no SPIFFE socket. Create a new VM with the identity daemon to get one.",
  "Not connected":
    "Normal while the VM boots for the first time. After that, the daemon's install probably failed. The reason is in /var/log/cloud-init-output.log in the VM.",
  Incompatible:
    "The daemon and this host's agent have no protocol version in common. Update the older one.",
  Connected:
    "Programs get this VM's certificate from /run/spire/sockets/agent.sock. If they get none, the daemon is not the cause.",
};

/** Where cloud-init keeps the installer. Running it again is safe. */
const installAgainCommand =
  "sudo sh /var/lib/cloud/instance/scripts/strato-guest-identity-install.sh";

function IdentityDaemonStatus({ vm }: { vm: VM }) {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    const timer = setInterval(() => setNow(Date.now()), 10_000);
    return () => clearInterval(timer);
  }, []);
  const status = identityDaemonStatus(vm, now);
  const version =
    status === "Connected" && vm.guestIdentityObservation?.daemonVersion;
  return (
    <div className="space-y-1">
      <p className="text-sm text-muted-foreground">Identity daemon</p>
      <p className="text-sm font-medium text-foreground">
        {status}
        {version ? ` (version ${version})` : ""}
      </p>
      {identityDaemonHints[status] && (
        <p className="text-xs text-muted-foreground">
          {identityDaemonHints[status]}
        </p>
      )}
      {status === "Not connected" && (
        <>
          <p className="text-xs text-muted-foreground">
            To install it again, stop and start the VM here, then run this in
            the VM:
          </p>
          <div className="flex items-start gap-2">
            <code className="break-all text-xs">{installAgainCommand}</code>
            <CopyButton
              value={installAgainCommand}
              label="Copy install command"
              className="h-6 w-6 shrink-0"
            />
          </div>
        </>
      )}
    </div>
  );
}

interface VMIdentityCardProps {
  vm: VM;
}

export function VMIdentityCard({ vm }: VMIdentityCardProps) {
  const identityState =
    vm.instanceIdentityStatus === "revoked"
      ? "revoked"
      : vm.spiffeId && vm.instanceIdentityPrincipalId
        ? "enabled"
        : "unavailable";
  const identityAvailable = identityState === "enabled";

  return (
    <Card className="bg-card border-border">
      <CardHeader>
        <div className="flex items-start justify-between gap-4">
          <CardTitle
            className="text-lg font-semibold text-foreground flex items-center gap-2"
            info="Anything running in this VM can act as this identity. What it may do is on the Access tab."
          >
            <Fingerprint className="h-5 w-5 text-info" />
            Instance identity
          </CardTitle>
          <Badge
            variant="outline"
            className={
              identityAvailable
                ? "border-success/60 bg-success/10 text-success"
                : identityState === "revoked"
                  ? "border-destructive/60 bg-destructive/10 text-destructive"
                  : "border-border bg-muted text-muted-foreground"
            }
          >
            {identityAvailable ? (
              <ShieldCheck className="h-3.5 w-3.5 mr-1" />
            ) : identityState === "revoked" ? (
              <ShieldOff className="h-3.5 w-3.5 mr-1" />
            ) : (
              <CircleHelp className="h-3.5 w-3.5 mr-1" />
            )}
            {identityAvailable
              ? "Enabled"
              : identityState === "revoked"
                ? "Revoked"
                : "Unavailable"}
          </Badge>
        </div>
      </CardHeader>
      <CardContent className="space-y-5">
        {identityAvailable ? (
          <>
            <div>
              <p className="text-sm text-muted-foreground mb-1">SPIFFE ID</p>
              <div className="flex items-center gap-2 rounded-md border border-border bg-background p-2">
                <code className="min-w-0 flex-1 break-all text-sm text-foreground">
                  {vm.spiffeId}
                </code>
                <CopyButton
                  value={vm.spiffeId!}
                  label="Copy SPIFFE ID"
                  toastMessage="SPIFFE ID copied"
                />
              </div>
            </div>

            {vm.metadataEnabled === false && (
              <p className="rounded-md border border-warning/40 bg-warning/10 p-3 text-sm text-warning">
                Instance metadata is off, so software in this VM can&apos;t get
                identity tokens. The identity and its access still exist.
              </p>
            )}

            <IdentityDaemonStatus vm={vm} />

          </>
        ) : identityState === "revoked" ? (
          <p className="text-sm text-muted-foreground">
            An administrator revoked this VM&apos;s identity. This is permanent.
            If you need a VM with an identity, create a new one.
          </p>
        ) : (
          <p className="text-sm text-muted-foreground">
            The control plane didn&apos;t say whether this identity is active.
            It may be, so check before you replace the VM or change its access.
          </p>
        )}
      </CardContent>
    </Card>
  );
}
