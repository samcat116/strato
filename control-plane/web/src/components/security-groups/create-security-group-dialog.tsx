"use client";

import { DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";

import { errorMessage } from "@/lib/errors";

import { useState } from "react";
import { MetadataFields, projectNode, useMetadataDraft } from "@/components/metadata";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { securityGroupsApi } from "@/lib/api/security-groups";
import { useProjectContext, NO_PROJECT_DESCRIPTION } from "@/providers";
import { toast } from "sonner";

interface CreateSecurityGroupDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onCreated?: () => void;
}

export function CreateSecurityGroupDialog({
  open,
  onOpenChange,
  onCreated,
}: CreateSecurityGroupDialogProps) {
  const [isLoading, setIsLoading] = useState(false);
  const [formData, setFormData] = useState({ name: "", description: "" });
  const metadata = useMetadataDraft();

  // The group is created in the project selected in the header switcher.
  const { currentProject } = useProjectContext();
  const projectId = currentProject?.id;

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    // Required: there is no default project to fall back to (issue #1059).
    // Without this the body would go out with the key dropped by
    // JSON.stringify and come back a 400 the user cannot act on.
    if (!projectId) {
      toast.error("Select a project first");
      return;
    }

    const name = formData.name.trim();
    if (!name) {
      toast.error("Please enter a security group name");
      return;
    }

    setIsLoading(true);
    try {
      await securityGroupsApi.create({
        name,
        description: formData.description.trim() || undefined,
        projectId,
        ...metadata.changes(),
      });
      toast.success(`Security group "${name}" created`);
      onOpenChange(false);
      onCreated?.();
      setFormData({ name: "", description: "" });
      metadata.reset();
    } catch (error) {
      toast.error(
        errorMessage(error, "Failed to create security group")
      );
    } finally {
      setIsLoading(false);
    }
  };

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="bg-card border-border text-foreground">
        <DialogHeader>
          <DialogTitle info="A new group allows no traffic until you add rules.">
            Create Security Group
          </DialogTitle>
          <DialogDescription className="text-muted-foreground">
            {currentProject
              ? `Create a new security group in ${currentProject.name}`
              : NO_PROJECT_DESCRIPTION}
          </DialogDescription>
        </DialogHeader>
        <form onSubmit={handleSubmit}>
          <div className="space-y-4 py-4">
            <div className="space-y-2">
              <Label htmlFor="securityGroupName" className="text-foreground">
                Name
              </Label>
              <Input
                id="securityGroupName"
                placeholder="web-servers"
                value={formData.name}
                onChange={(e) =>
                  setFormData({ ...formData, name: e.target.value })
                }
                className="bg-background border-border text-foreground"
                disabled={isLoading}
                autoFocus
              />
            </div>
            <div className="space-y-2">
              <Label
                htmlFor="securityGroupDescription"
                className="text-foreground"
              >
                Description (optional)
              </Label>
              <Input
                id="securityGroupDescription"
                placeholder="Allow HTTP/HTTPS from anywhere"
                value={formData.description}
                onChange={(e) =>
                  setFormData({ ...formData, description: e.target.value })
                }
                className="bg-background border-border text-foreground"
                disabled={isLoading}
              />
            </div>
            <MetadataFields draft={metadata} node={projectNode(projectId)} />
          </div>
          <DialogSubmitFooter
            submitLabel="Create Security Group"
            pendingLabel="Creating..."
            isPending={isLoading}
            disabled={!projectId}
            onCancel={() => onOpenChange(false)}
          />
        </form>
      </DialogContent>
    </Dialog>
  );
}
