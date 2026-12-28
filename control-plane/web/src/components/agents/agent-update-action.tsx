"use client";

import { errorMessage } from "@/lib/errors";

import { useState } from "react";
import { ArrowUpCircle, Loader2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { toast } from "sonner";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { useUpdateAgent, usePermissions } from "@/lib/hooks";
import { ApiError } from "@/lib/api/client";
import type { Agent } from "@/types/api";

interface AgentUpdateActionProps {
  agent: Agent;
  compact?: boolean;
  allowCustom?: boolean;
}

/**
 * "Update" button shown when an online agent runs a version older than the
 * deployment's target. Confirms the restart caveats, then assigns the update as
 * desired state (STR-145): the request returns as soon as the assignment is
 * durable, and the agent converges on its next sync — its progress shows on the
 * auto-update card.
 *
 * A 409 is a refusal. One of them — hosted sandboxes, whose runtime does not
 * re-adopt after a restart — the operator may override, so the dialog surfaces
 * the reason and offers a force retry. The others (offline, already at the
 * target, too old a wire protocol) are not waivable, and force would return the
 * identical refusal, so they get the reason without the retry. "Already at the
 * target" is reachable by a race — the agent re-registers between the list
 * render and the click — which is exactly when a dead retry button is most
 * tempting. Matching on prose is the weak part; a machine-readable refusal code
 * on the endpoint would be the real fix.
 */
export function AgentUpdateAction({ agent }: { agent: Agent }) {
  const node = { type: "agent", id: agent.id } as const;
  const { permissions } = usePermissions([
    { key: "manage", action: "agent:manage", node },
    { key: "artifact", action: "agent:updateArtifact", node },
  ]);
  return permissions.manage ? (
    <AgentUpdateButton key={agent.id} agent={agent} allowCustom={permissions.artifact} />
  ) : null;
}

// The table batches permission checks for all its rows before rendering this.
export function AgentUpdateButton({ agent, compact, allowCustom = false }: AgentUpdateActionProps) {
  const [open, setOpen] = useState(false);
  const [conflict, setConflict] = useState<string | null>(null);
  const updateAgent = useUpdateAgent();
  const [custom, setCustom] = useState(false);
  const [url, setUrl] = useState("");
  const [checksum, setChecksum] = useState("");
  const [kind, setKind] = useState<"tarball" | "binary">("tarball");
  const [member, setMember] = useState("");
  const [version, setVersion] = useState("");
  const [verified, setVerified] = useState(false);
  const explicit = allowCustom && custom;
  const invalid =
    explicit &&
    (!verified ||
      !/^https?:\/\/[^\s]+$/i.test(url.trim()) ||
      !/^[a-f0-9]{64}$/i.test(checksum.trim()) ||
      (!version.trim() && !agent.targetVersion));
  // Only the sandbox caveat is waivable; see the note above.
  const forceWaivable = conflict?.includes("sandbox") ?? false;

  if ((!agent.updateAvailable && !allowCustom) || !agent.isOnline) {
    return null;
  }

  const closeDialog = () => {
    setOpen(false);
    setConflict(null);
    setCustom(false);
    setUrl("");
    setChecksum("");
    setVersion("");
    setMember("");
    setKind("tarball");
    setVerified(false);
  };

  const handleUpdate = async (force: boolean) => {
    try {
      if (invalid) return;
      const result = await updateAgent.mutateAsync({
        id: agent.id,
        force,
        ...(explicit && {
          artifactUrl: url.trim(),
          sha256: checksum.trim(),
          artifactKind: kind,
          tarballMember: kind === "tarball" ? member.trim() || undefined : undefined,
          targetVersion: version.trim() || undefined,
        }),
      });
      closeDialog();
      toast.success(
        result.message ?? `Agent is updating to ${result.targetVersion} and restarting`
      );
    } catch (error) {
      if (error instanceof ApiError && error.status === 409) {
        // Refused with a reason the operator may override — offer force.
        setConflict(error.message);
      } else {
        closeDialog();
        toast.error(errorMessage(error, "Failed to update agent"));
      }
    }
  };

  return (
    <>
      <Button
        variant="outline"
        size={compact ? "sm" : "default"}
        className="border-warning/50 text-warning hover:bg-warning/10"
        onClick={() => {
          setCustom(!agent.updateAvailable);
          setOpen(true);
        }}
      >
        <ArrowUpCircle className="h-4 w-4" />
        {agent.updateAvailable ? "Update" : "Custom update"}
      </Button>

      <Dialog open={open} onOpenChange={(next) => !next && !updateAgent.isPending && closeDialog()}>
        <DialogContent className="overflow-y-auto bg-card border-border text-foreground">
          <DialogHeader>
            <DialogTitle>
              Update {agent.name}
              {!explicit && agent.targetVersion ? ` to ${agent.targetVersion}` : ""}?
            </DialogTitle>
            <DialogDescription className="text-muted-foreground" asChild>
              <div className="space-y-2">
                <p>
                  The agent is told which build to run; it downloads the new binary,
                  verifies its checksum, and restarts into it on its next sync. During
                  the restart:
                </p>
                <ul className="list-disc pl-5 space-y-1">
                  <li>The agent briefly disconnects; it re-registers automatically.</li>
                  <li>
                    Running VMs (QEMU and Firecracker) keep running and are re-adopted
                    afterwards.
                  </li>
                  <li>
                    Running sandboxes are <span className="font-medium">not</span> yet
                    re-adopted — they keep running but can only be deleted afterwards.
                  </li>
                </ul>
                <p>
                  If the update fails verification, the current binary stays in place. The
                  replaced binary is kept next to it as <code>.prev</code> for manual
                  rollback.
                </p>
              </div>
            </DialogDescription>
          </DialogHeader>
          {allowCustom && (
            <fieldset
              className="space-y-3 text-sm"
              disabled={updateAgent.isPending || !!conflict}
              onChange={(event) => {
                if ((event.target as HTMLInputElement).id !== "artifact-verified")
                  setVerified(false);
              }}
            >
              {agent.updateAvailable && (
                <label className="flex gap-2">
                  <input
                    type="checkbox"
                    checked={custom}
                    onChange={(e) => setCustom(e.target.checked)}
                  />{" "}
                  Use a custom build
                </label>
              )}
              {explicit && (
                <>
                  <Field id="artifact-url" label="Artifact URL">
                    <Input
                      id="artifact-url"
                      value={url}
                      placeholder="https://"
                      onChange={(e) => setUrl(e.target.value)}
                    />
                  </Field>
                  <Field id="artifact-checksum" label="SHA-256 (64 hex digits)">
                    <Input
                      id="artifact-checksum"
                      value={checksum}
                      onChange={(e) => setChecksum(e.target.value)}
                    />
                  </Field>
                  <Field id="artifact-version" label="Version reported by this build">
                    <Input
                      id="artifact-version"
                      placeholder={agent.targetVersion || "Required"}
                      value={version}
                      onChange={(e) => setVersion(e.target.value)}
                    />
                  </Field>
                  <Field id="artifact-kind" label="Artifact format">
                    <NativeSelect
                      id="artifact-kind"
                      value={kind}
                      onChange={(e) => setKind(e.target.value === "binary" ? "binary" : "tarball")}
                    >
                      <option value="tarball">Tarball</option>
                      <option value="binary">Binary</option>
                    </NativeSelect>
                  </Field>
                  {kind === "tarball" && (
                    <Field id="artifact-member" label="Tarball member">
                      <Input
                        id="artifact-member"
                        value={member}
                        placeholder="strato-agent"
                        onChange={(e) => setMember(e.target.value)}
                      />
                    </Field>
                  )}
                  <label className="flex items-start gap-2 text-warning">
                    <input
                      id="artifact-verified"
                      type="checkbox"
                      checked={verified}
                      onChange={(e) => setVerified(e.target.checked)}
                    />
                    I verified the source and checksum. This build will run on {agent.name} with
                    agent privileges.
                  </label>
                </>
              )}
            </fieldset>
          )}
          {conflict && (
            <p className="text-sm text-warning">
              {conflict}
            </p>
          )}
          {updateAgent.isPending && (
            <p className="text-sm text-muted-foreground">Assigning the update…</p>
          )}
          <DialogFooter>
            <Button
              variant="outline"
              className="border-input"
              onClick={closeDialog}
              disabled={updateAgent.isPending}
            >
              Cancel
            </Button>
            {(conflict === null || forceWaivable) && (
              <Button
                onClick={() => handleUpdate(forceWaivable)}
                disabled={updateAgent.isPending || invalid}
              >
                {updateAgent.isPending ? (
                  <Loader2 className="h-4 w-4 animate-spin" />
                ) : (
                  <ArrowUpCircle className="h-4 w-4" />
                )}
                {forceWaivable ? "Force update" : "Update"}
              </Button>
            )}
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </>
  );
}
