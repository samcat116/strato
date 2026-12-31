"use client";

import { useEffect, useState } from "react";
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
import { Ipv4Fields, emptyIpv4Form, ipv4FormError, parseIpv4Form } from "./ipv4-fields";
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

// Loose IPv6 CIDR check requiring /64 (the only tenant prefix length the
// server accepts); the server fully validates.
const CIDR6_PATTERN = /^[0-9a-fA-F:]+\/64$/;

export function CreateNetworkDialog({
  open,
  onOpenChange,
  onCreated,
}: CreateNetworkDialogProps) {
  const [isLoading, setIsLoading] = useState(false);
  const [name, setName] = useState("");
  const [subnet6, setSubnet6] = useState("");
  const [ipv4, setIpv4] = useState(emptyIpv4Form);
  const [dhcp, setDhcp] = useState<DhcpFormState>(emptyDhcpForm);
  const [externalAccess, setExternalAccess] = useState(true);
  const [metadataEnabled, setMetadataEnabled] = useState(true);
  const [resolverEnabled, setResolverEnabled] = useState(true);
  const [privateObjectStorage, setPrivateObjectStorage] = useState(false);
  const [siteId, setSiteId] = useState("");
  const metadata = useMetadataDraft();
  const { data: sites, isLoading: sitesLoading } = useSites();

  const site = sites?.find((site) => site.id === siteId);

  // The network is created in the project selected in the header switcher.
  const { currentProject } = useProjectContext();
  const projectId = currentProject?.id;

  useEffect(() => {
    if (!siteId && sites?.length === 1) setSiteId(sites[0].id);
  }, [siteId, sites]);

  const resetForm = () => {
    setName("");
    setSubnet6("");
    setIpv4(emptyIpv4Form);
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

    const trimmedName = name.trim();
    if (!trimmedName) {
      toast.error("Please enter a network name");
      return;
    }

    const customSubnet6 = subnet6.trim();
    if (customSubnet6 && !CIDR6_PATTERN.test(customSubnet6)) {
      toast.error("IPv6 subnet must be a /64, e.g. fd12:3456:789a::/64");
      return;
    }

    const ipv4Error = ipv4FormError(ipv4);
    if (ipv4Error) {
      toast.error(ipv4Error);
      return;
    }

    setIsLoading(true);
    try {
      await networksApi.create({
        name: trimmedName,
        // Without one, the server generates a ULA /64.
        subnet6: customSubnet6 || undefined,
        ...parseIpv4Form(ipv4),
        projectId,
        siteId,
        ...parseDhcpForm(dhcp),
        externalAccess,
        metadataEnabled,
        resolverEnabled,
        privateObjectStorage,
        ...metadata.changes(),
      });
      toast.success(`Network "${trimmedName}" created`);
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
            <Field id="networkName" label="Name" className="sm:col-span-2">
              <Input
                id="networkName"
                placeholder="app-net"
                value={name}
                onChange={(e) => setName(e.target.value)}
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
          </div>
          <div className="grid gap-4 sm:grid-cols-3">
            <Field
              id="networkSubnet6"
              label="IPv6 subnet"
              info="Leave it empty to generate a unique local (ULA) /64, or enter your own /64. The gateway is ::1 in it."
            >
              <Input
                id="networkSubnet6"
                placeholder="Generate a ULA /64"
                value={subnet6}
                onChange={(e) => setSubnet6(e.target.value)}
                className="font-mono"
              />
            </Field>
            <Ipv4Fields value={ipv4} onChange={setIpv4} />
          </div>
          <NetworkServicesFields
            hasIpv4={ipv4.enabled}
            nat64={site?.nat64}
            uplinkWarning={
              site?.hasIPv6Uplink === false && !ipv4.enabled && site.nat64 !== "gateway"
                ? "This site has no IPv6 uplink, so guests can't reach the internet without an IPv4 subnet."
                : undefined
            }
            externalAccess={externalAccess}
            onExternalAccessChange={setExternalAccess}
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
