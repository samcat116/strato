"use client";

import { useEffect, useState } from "react";
import { CheckboxField } from "@/components/ui/checkbox-field";
import { MetadataFields, projectNode, useMetadataDraft } from "@/components/metadata";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { DialogForm } from "@/components/ui/dialog-form";
import { DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { errorMessage } from "@/lib/errors";
import { networksApi } from "@/lib/api/networks";
import { useSites } from "@/lib/hooks/use-sites";
import { useProjectContext, NO_PROJECT_DESCRIPTION } from "@/providers";
import { toast } from "sonner";
import { ExternalAccessField } from "./external-access-field";
import {
  NetworkServicesFields,
  emptyDhcpForm,
  parseDhcpForm,
  type DhcpFormState,
} from "./network-services-fields";

interface CreateNetworkDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onCreated?: () => void;
}

// A loose sanity check; the server is the source of truth for CIDR validity.
const CIDR_PATTERN = /^(\d{1,3}\.){3}\d{1,3}\/\d{1,2}$/;
// Loose IPv6 CIDR check requiring /64 (the only tenant prefix length the
// server accepts); the server fully validates.
const CIDR6_PATTERN = /^[0-9a-fA-F:]+\/64$/;

export function CreateNetworkDialog({
  open,
  onOpenChange,
  onCreated,
}: CreateNetworkDialogProps) {
  const [isLoading, setIsLoading] = useState(false);
  const [formData, setFormData] = useState({
    name: "",
    subnet: "",
    gateway: "",
    subnet6: "",
  });
  const [ipv6Enabled, setIpv6Enabled] = useState(true);
  const [dhcp, setDhcp] = useState<DhcpFormState>(emptyDhcpForm);
  const [externalAccess, setExternalAccess] = useState(true);
  const [metadataEnabled, setMetadataEnabled] = useState(true);
  const [resolverEnabled, setResolverEnabled] = useState(true);
  const [privateObjectStorage, setPrivateObjectStorage] = useState(false);
  const [siteId, setSiteId] = useState("");
  const metadata = useMetadataDraft();
  const { data: sites, isLoading: sitesLoading } = useSites();

  // The network is created in the project selected in the header switcher.
  const { currentProject } = useProjectContext();
  const projectId = currentProject?.id;

  useEffect(() => {
    if (!siteId && sites?.length === 1) setSiteId(sites[0].id);
  }, [siteId, sites]);

  const resetForm = () => {
    setFormData({ name: "", subnet: "", gateway: "", subnet6: "" });
    setIpv6Enabled(true);
    setDhcp(emptyDhcpForm);
    setExternalAccess(true);
    setMetadataEnabled(true);
    setResolverEnabled(true);
    setPrivateObjectStorage(false);
    setSiteId("");
    metadata.reset();
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    // Required: there is no default project to fall back to (issue #1059).
    // Without this the body would go out with the key dropped by
    // JSON.stringify and come back a 400 the user cannot act on.
    if (!projectId) {
      toast.error("Select a project first");
      return;
    }
    if (!siteId) {
      toast.error("Select the site that will realize this network");
      return;
    }

    const name = formData.name.trim();
    if (!name) {
      toast.error("Please enter a network name");
      return;
    }

    const subnet = formData.subnet.trim();
    if (!CIDR_PATTERN.test(subnet)) {
      toast.error("Subnet must be in CIDR notation, e.g. 10.0.0.0/24");
      return;
    }

    const subnet6 = formData.subnet6.trim();
    if (ipv6Enabled && subnet6 && !CIDR6_PATTERN.test(subnet6)) {
      toast.error("IPv6 subnet must be a /64, e.g. fd12:3456:789a::/64");
      return;
    }

    setIsLoading(true);
    try {
      await networksApi.create({
        name,
        subnet,
        gateway: formData.gateway.trim() || undefined,
        // Omitted subnet6 with IPv6 enabled → the server generates a ULA /64.
        subnet6: ipv6Enabled && subnet6 ? subnet6 : undefined,
        ipv6Enabled: ipv6Enabled ? undefined : false,
        projectId,
        siteId,
        ...parseDhcpForm(dhcp),
        externalAccess,
        metadataEnabled,
        resolverEnabled,
        privateObjectStorage,
        ...metadata.changes(),
      });
      toast.success(`Network "${name}" created`);
      onOpenChange(false);
      onCreated?.();
      resetForm();
    } catch (error) {
      toast.error(
        errorMessage(error, "Failed to create network")
      );
    } finally {
      setIsLoading(false);
    }
  };

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent size="xl">
        <DialogHeader>
          <DialogTitle>Create Network</DialogTitle>
          <DialogDescription>
            {currentProject
              ? `Create a new network in ${currentProject.name}`
              : NO_PROJECT_DESCRIPTION}
          </DialogDescription>
        </DialogHeader>
        <DialogForm
          onSubmit={handleSubmit}
          disabled={isLoading}
          footer={
            <DialogSubmitFooter
              submitLabel="Create Network"
              pendingLabel="Creating..."
              isPending={isLoading}
              disabled={sitesLoading || !projectId || !siteId}
              onCancel={() => onOpenChange(false)}
            />
          }
        >
          <div className="grid gap-4 sm:grid-cols-3">
            <Field id="networkName" label="Name">
              <Input
                id="networkName"
                placeholder="app-net"
                value={formData.name}
                onChange={(e) =>
                  setFormData({ ...formData, name: e.target.value })
                }
                autoFocus
              />
            </Field>
            <Field id="networkSite" label="Site">
              <NativeSelect
                id="networkSite"
                value={siteId}
                onChange={(e) => setSiteId(e.target.value)}
                disabled={sitesLoading}
              >
                <option value="" disabled>
                  {sitesLoading ? "Loading sites…" : "Select a site"}
                </option>
                {sites?.map((site) => (
                  <option key={site.id} value={site.id}>
                    {site.name}
                  </option>
                ))}
              </NativeSelect>
            </Field>
            <ExternalAccessField
              checked={externalAccess}
              onCheckedChange={setExternalAccess}
            />
          </div>
          <div className="grid gap-4 sm:grid-cols-3">
            <Field
              id="networkSubnet"
              label="Subnet (CIDR)"
              hint="Prefix must be between /8 and /30."
            >
              <Input
                id="networkSubnet"
                placeholder="10.0.0.0/24"
                value={formData.subnet}
                onChange={(e) =>
                  setFormData({ ...formData, subnet: e.target.value })
                }
                className="font-mono"
              />
            </Field>
            <Field
              id="networkGateway"
              label="Gateway (optional)"
              info="Defaults to the first host address. Changing it later only affects new VMs."
            >
              <Input
                id="networkGateway"
                placeholder="10.0.0.1"
                value={formData.gateway}
                onChange={(e) =>
                  setFormData({ ...formData, gateway: e.target.value })
                }
                className="font-mono"
              />
            </Field>
            <div className="space-y-2">
              <CheckboxField
                id="networkIpv6Enabled"
                label="IPv6 (dual-stack)"
                info="Leave the prefix empty to generate one, or enter your own /64. The gateway is ::1 in the prefix."
                checked={ipv6Enabled}
                onCheckedChange={setIpv6Enabled}
                className="h-3.5 items-center"
              />
              <Input
                id="networkSubnet6"
                aria-label="IPv6 prefix"
                placeholder={ipv6Enabled ? "Auto-generate a ULA /64" : "Off"}
                value={ipv6Enabled ? formData.subnet6 : ""}
                onChange={(e) =>
                  setFormData({ ...formData, subnet6: e.target.value })
                }
                className="font-mono"
                disabled={!ipv6Enabled}
              />
            </div>
          </div>
          <NetworkServicesFields
            dhcp={dhcp}
            onDhcpChange={setDhcp}
            resolverEnabled={resolverEnabled}
            onResolverEnabledChange={setResolverEnabled}
            metadataEnabled={metadataEnabled}
            onMetadataEnabledChange={setMetadataEnabled}
            privateObjectStorage={privateObjectStorage}
            onPrivateObjectStorageChange={setPrivateObjectStorage}
          />
          <MetadataFields columns draft={metadata} node={projectNode(projectId)} />
        </DialogForm>
      </DialogContent>
    </Dialog>
  );
}
