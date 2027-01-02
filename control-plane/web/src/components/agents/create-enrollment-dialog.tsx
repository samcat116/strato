"use client";

import { CopyableCode } from "@/components/ui/copyable-code";
import {
  DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";

import { formatDateTime } from "@/lib/format-time";

import { errorMessage } from "@/lib/errors";

import { useEffect,
  useState } from "react";
import { Button } from "@/components/ui/button";
import { CheckboxField } from "@/components/ui/checkbox-field";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { agentsApi } from "@/lib/api/agents";
import { useSites } from "@/lib/hooks/use-sites";
import { useOrganization } from "@/providers";
import { toast } from "sonner";
import type { AgentEnrollment } from "@/types/api";

interface CreateEnrollmentDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onCreated?: () => void;
}

export function CreateEnrollmentDialog({
  open,
  onOpenChange,
  onCreated,
}: CreateEnrollmentDialogProps) {
  // The agent becomes dedicated capacity for the org selected in the sidebar
  // switcher.
  const { currentOrg } = useOrganization();
  // Every enrollment must join a site (availability zone) in the current org.
  const { data: sites, isLoading: sitesLoading } = useSites();
  const [isLoading, setIsLoading] = useState(false);
  const [agentName, setAgentName] = useState("");
  const [siteId, setSiteId] = useState("");
  const [expirationHours, setExpirationHours] = useState("24");
  const [enrollment, setEnrollment] = useState<AgentEnrollment | null>(null);
  const [runsSandboxes, setRunsSandboxes] = useState(false);

  // Every org has at least a default site, so the common case is a single
  // option — preselect it so the operator only has to name the agent. With
  // multiple sites, leave the choice to them.
  useEffect(() => {
    if (!siteId && sites?.length === 1) {
      setSiteId(sites[0].id);
    }
  }, [sites, siteId]);

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    if (!agentName.trim()) {
      toast.error("Please enter an agent name");
      return;
    }

    if (!currentOrg) {
      toast.error("Select an organization before creating an enrollment");
      return;
    }

    if (!siteId) {
      toast.error("Select a site for the agent to join");
      return;
    }

    setIsLoading(true);
    try {
      const created = await agentsApi.createEnrollment({
        agentName,
        expirationHours: parseInt(expirationHours) || 24,
        organizationId: currentOrg.id,
        siteId,
      });
      setEnrollment(created);
      onCreated?.();
    } catch (error) {
      toast.error(
        errorMessage(error, "Failed to create enrollment")
      );
    } finally {
      setIsLoading(false);
    }
  };

  const handleClose = () => {
    onOpenChange(false);
    // Reset state after close animation
    setTimeout(() => {
      setAgentName("");
      setSiteId("");
      setExpirationHours("24");
      setEnrollment(null);
      setRunsSandboxes(false);
    }, 200);
  };

  return (
    <Dialog open={open} onOpenChange={handleClose}>
      <DialogContent className="bg-card border-border text-foreground sm:max-w-2xl max-h-[85vh] overflow-y-auto">
        <DialogHeader>
          <DialogTitle>
            {enrollment ? "Agent Enrollment Created" : "Add Compute Agent"}
          </DialogTitle>
          {(enrollment || currentOrg) && (
            <DialogDescription>
              {enrollment
                ? "Run this command on the hypervisor host to enroll the agent"
                : `Only workloads of ${currentOrg?.name} will run on this host.`}
            </DialogDescription>
          )}
        </DialogHeader>

        {enrollment ? (
          <div className="space-y-4 py-4 min-w-0">
            <CheckboxField
              id="runsSandboxes"
              label="Run sandboxes on this host"
              info="Also installs Firecracker and the sandbox guest image. The host needs KVM. Without this, it runs VMs only. You can add sandboxes later by running the installer again with --sandbox-guest."
              checked={runsSandboxes}
              onCheckedChange={setRunsSandboxes}
            />
            <CopyableCode
              label="This command installs the agent and connects the host:"
              value={
                enrollment.bootstrapCommand +
                (runsSandboxes ? " --sandbox-guest" : "")
              }
              copyLabel="Copy bootstrap command"
              toastMessage="Bootstrap command copied to clipboard"
              wrap
              info="It gets the host a SPIRE identity with a one-time token, joins the control plane over mTLS and sets up telemetry."
            />

            <div className="p-4 bg-background rounded-lg border border-border space-y-3">
              <div className="flex flex-col gap-1 min-w-0">
                <Label className="text-muted-foreground text-sm">
                  SPIFFE ID
                </Label>
                <code className="text-sm font-mono text-foreground break-all">
                  {enrollment.spiffeId}
                </code>
              </div>
              <div className="flex flex-col gap-1 min-w-0">
                <Label className="text-muted-foreground text-sm">
                  Trust domain
                </Label>
                <code className="text-sm font-mono text-foreground break-all">
                  {enrollment.trustDomain}
                </code>
              </div>
              <div className="flex flex-col gap-1 min-w-0">
                <Label className="text-muted-foreground text-sm">
                  SPIRE server
                </Label>
                <code className="text-sm font-mono text-foreground break-all">
                  {enrollment.spireServerAddress}
                </code>
              </div>
            </div>

            <div className="p-4 bg-info/10 rounded-lg border border-info/30">
              <p className="text-sm text-info">
                <strong>Important:</strong> The token in this command is shown
                once. It works until the agent registers, or until the time
                below.
              </p>
              <p className="text-sm text-muted-foreground mt-2">
                Expires: {formatDateTime(enrollment.expiresAt)}
              </p>
            </div>
          </div>
        ) : (
          <form onSubmit={handleSubmit}>
            <div className="space-y-4 py-4">
              <div className="space-y-2">
                <Label htmlFor="agentName" className="text-foreground">
                  Agent Name
                </Label>
                <Input
                  id="agentName"
                  placeholder="my-hypervisor-01"
                  value={agentName}
                  onChange={(e) => setAgentName(e.target.value)}
                  className="bg-background border-border text-foreground"
                  disabled={isLoading}
                />
              </div>
              <div className="space-y-2">
                <Label htmlFor="site" className="text-foreground">
                  Site
                </Label>
                {!sitesLoading && sites && sites.length === 0 ? (
                  <p className="text-sm text-muted-foreground">
                    No sites exist in {currentOrg?.name ?? "this organization"}.
                    Create one first, because every agent belongs to a site.
                  </p>
                ) : (
                  <Select
                    value={siteId}
                    onValueChange={setSiteId}
                    disabled={isLoading || sitesLoading}
                  >
                    <SelectTrigger
                      id="site"
                      className="bg-background border-border text-foreground"
                    >
                      <SelectValue
                        placeholder={
                          sitesLoading ? "Loading sites…" : "Select a site"
                        }
                      />
                    </SelectTrigger>
                    <SelectContent className="bg-card border-border">
                      {sites?.map((site) => (
                        <SelectItem
                          key={site.id}
                          value={site.id}
                          className="text-foreground focus:bg-accent focus:text-accent-foreground"
                        >
                          {site.name}
                        </SelectItem>
                      ))}
                    </SelectContent>
                  </Select>
                )}
              </div>
              <div className="space-y-2">
                <Label htmlFor="expiration" className="text-foreground">
                  Enrollment Expiration (hours)
                </Label>
                <Input
                  id="expiration"
                  type="number"
                  min="1"
                  max="720"
                  value={expirationHours}
                  onChange={(e) => setExpirationHours(e.target.value)}
                  className="bg-background border-border text-foreground"
                  disabled={isLoading}
                />
              </div>
            </div>
            <DialogSubmitFooter
              submitLabel="Create Enrollment"
              pendingLabel="Creating..."
              isPending={isLoading}
              disabled={!siteId}
              onCancel={handleClose}
            />
          </form>
        )}

        {enrollment && (
          <DialogFooter>
            <Button
              onClick={handleClose}
              className="bg-primary hover:bg-primary/90"
            >
              Done
            </Button>
          </DialogFooter>
        )}
      </DialogContent>
    </Dialog>
  );
}
