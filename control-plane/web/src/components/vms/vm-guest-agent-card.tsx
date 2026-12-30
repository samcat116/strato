"use client";

import { useEffect, useState } from "react";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import type { VM } from "@/types/api";

function guestAgentOptIn(vm: VM): string {
  if (vm.guestAgentEnabled === undefined) return "Unknown";
  return vm.guestAgentEnabled ? "Enabled" : "Disabled";
}

export function guestAgentReachability(vm: VM, now: number): string {
  if (vm.guestAgentEnabled === undefined) return "Unknown";
  if (!vm.guestAgentEnabled) return "Not enabled";
  if (vm.status !== "Running") return "Not running";
  const observation = vm.guestAgentObservation;
  const age = observation ? now - Date.parse(observation.checkedAt) : NaN;
  if (!Number.isFinite(age) || age < -5000 || age >= 90_000) return "Unknown";
  return observation?.reachable ? "Reachable" : "Unreachable";
}

export function VMGuestAgentCard({ vm }: { vm: VM }) {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    const timer = setInterval(() => setNow(Date.now()), 10_000);
    return () => clearInterval(timer);
  }, []);
  return (
    <Card>
      <CardHeader>
        <CardTitle info="“Enabled” means that Strato asked for the agent at first boot. The install can still fail, for example without cloud-init or when the download fails. “Reachability” shows whether the agent answered in the last 90 seconds. This isn't the QEMU guest agent.">
          Strato guest agent
        </CardTitle>
      </CardHeader>
      <CardContent className="space-y-2 text-sm">
        <p>Opt-in: <strong>{guestAgentOptIn(vm)}</strong></p>
        <p className="text-xs text-muted-foreground">Recreate the VM to change this.</p>
        <p>Reachability: <strong>{guestAgentReachability(vm, now)}</strong></p>
        {vm.guestAgentObservation && (
          <p className="text-xs text-muted-foreground">Last probe: {vm.guestAgentObservation.checkedAt}</p>
        )}
      </CardContent>
    </Card>
  );
}
