"use client";

import { useState, useMemo, useCallback } from "react";
import Link from "next/link";
import { AlertTriangle } from "lucide-react";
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
import {
  EnvironmentField,
  selectedEnvironment,
  type EnvironmentChoice,
} from "@/components/projects/environment-field";
import { WorkloadResourceClassField } from "@/components/ui/workload-resource-class-field";
import { Input, noAutofill } from "@/components/ui/input";
import { Field } from "@/components/ui/field";
import { NativeSelect } from "@/components/ui/native-select";
import { cn } from "@/lib/utils";
import { networkLabel } from "@/lib/network-label";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import { VMHardwareFields } from "@/components/vms/create-vm-hardware-fields";
import {
  VMNetworkInterfacesFields,
  initialNIC,
  type NICRow,
} from "@/components/vms/create-vm-network-fields";
import { VMGuestOptionsFields } from "@/components/vms/create-vm-guest-options-fields";
import { VMImageSelector } from "@/components/vms/create-vm-image-selector";
import {
  HOST_CPU_TYPE,
  VMCPUTypeSelect,
} from "@/components/vms/vm-cpu-type-select";
import { vmsApi } from "@/lib/api/vms";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import { useImages } from "@/lib/hooks/use-images";
import { useNetworks } from "@/lib/hooks/use-networks";
import { useProjectStoragePools } from "@/lib/hooks";
import { useSecurityGroups } from "@/lib/hooks/use-security-groups";
import { useProjectContext, NO_PROJECT_DESCRIPTION } from "@/providers";
import type { HypervisorType, MetadataSource, VolumeBlockMode, WorkloadResourceClassReference } from "@/types/api";
import { toast } from "sonner";

type VMFormTab = "general" | "compute" | "networking" | "guest" | "labels";

const GIB = 1024 ** 3;

const SIZE_FIELDS = [
  { field: "cpu", label: "CPU cores", min: 1 },
  { field: "memory", label: "Memory", min: 1 },
  { field: "disk", label: "Disk", min: 10 },
] as const;

/** How far a running VM can grow. The limits are the API's own. */
const MAXIMUM_FIELDS = [
  { field: "maxCpu", startField: "cpu", label: "Maximum CPU", limit: 512 },
  {
    field: "maxMemory",
    startField: "memory",
    label: "Maximum memory",
    limit: 64 * 1024,
  },
] as const;

/** What Firecracker boots with when neither the VM nor its image says. */
const FIRECRACKER_CMDLINE = "console=ttyS0 reboot=k panic=1 pci=off";
const MAX_CMDLINE_BYTES = 4096;

const TAB_PANEL = "space-y-4 sm:min-h-[24rem]";

interface CreateVMDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onCreated?: () => void;
}

export function CreateVMDialog({
  open,
  onOpenChange,
  onCreated,
}: CreateVMDialogProps) {
  const { isLoading, run } = useAcceptedMutation();
  const [tab, setTab] = useState<VMFormTab>("general");
  const [hypervisor, setHypervisor] = useState<HypervisorType | "">("");
  const [quotaError, setQuotaError] = useState<string | null>(null);
  const metadata = useMetadataDraft();
  const [formData, setFormData] = useState({
    name: "",
    hostname: "",
    resourceClass: null as WorkloadResourceClassReference | null,
    description: "",
    imageId: "",
    cpu: "2",
    memory: "4",
    disk: "50",
    // Blank means no headroom: the maximum is the starting size.
    maxCpu: "",
    maxMemory: "",
    cpuType: "",
    environment: null as EnvironmentChoice | null,
    cmdline: "",
    blockMode: "conservative" as VolumeBlockMode,
    poolId: "",
    poolProjectId: "",
    sshPublicKey: "",
    userData: "",
  });
  // Machine profile (backend issue #565). Off by default: they cost a signed
  // firmware build and an swtpm process, and only Windows-class guests need them.
  const [secureBoot, setSecureBoot] = useState(false);
  const [tpm, setTpm] = useState(false);
  // Graphics console (backend issue #566). Off by default — headless is
  // cheaper, and most guests are reached over SSH — but it cannot be turned on
  // later, so this is the only chance to ask for it.
  const [graphicsConsole, setGraphicsConsole] = useState(false);
  const [guestAgentEnabled, setGuestAgentEnabled] = useState(false);
  const [guestIdentityEnabled, setGuestIdentityEnabled] = useState(false);
  // On by default: IMDS-backed bootstrap needs the listener, while ISO-backed
  // VMs can still use it as a guest metadata API.
  const [metadataEnabled, setMetadataEnabled] = useState(true);
  const [metadataSource, setMetadataSource] = useState<MetadataSource>("imds");
  const [networkInterfaces, setNetworkInterfaces] = useState<NICRow[]>([
    initialNIC(),
  ]);

  // The VM is created in the project selected in the header switcher.
  const { currentProject } = useProjectContext();
  const projectId = currentProject?.id;
  const { data: images, isLoading: imagesLoading } = useImages(projectId);
  const poolsQuery = useProjectStoragePools(projectId);
  const selectablePools = useMemo(
    () =>
      (poolsQuery.data ?? []).filter(
        (pool) =>
          pool.id &&
          !(pool.mode === "local" && pool.name === "default")
      ),
    [poolsQuery.data]
  );
  const selectedPoolId =
    formData.poolProjectId === projectId ? formData.poolId : "";
  const selectedPool = selectablePools.find((pool) => pool.id === selectedPoolId);
  // The list always includes the global "default" network, so it is present
  // even when scoped to a project.
  const { data: networks = [] } = useNetworks(projectId);
  const {
    data: securityGroups = [],
    isError: securityGroupsFailed,
  } = useSecurityGroups(projectId);


  // Filter to only show ready images with valid IDs (memoized to prevent dependency changes on every render)
  const readyImages = useMemo(
    () => images?.filter((img) => img.status === "ready" && img.id) || [],
    [images]
  );

  const selectedImage = useMemo(
    () => readyImages.find((img) => img.id === formData.imageId),
    [readyImages, formData.imageId]
  );
  const compatible = selectedImage?.compatibleHypervisors ?? [];
  const effectiveHypervisor = hypervisor || (compatible.length === 1 ? compatible[0] : "qemu");
  const isFirecracker = effectiveHypervisor === "firecracker";
  const isAppleVirtualization = effectiveHypervisor === "apple_virtualization";
  const isQEMU = effectiveHypervisor === "qemu";
  const canChooseCPUType = isQEMU && selectedImage?.architecture !== "arm64";
  const allSelectedNetworksDisableMetadata = useMemo(
    () =>
      networkInterfaces.every((nic) => {
        const network = networks.find((candidate) => candidate.id === nic.networkId);
        return network !== undefined && !network.metadataEnabled;
      }),
    [networkInterfaces, networks]
  );
  const metadataSourceForcedToISO =
    !isQEMU || !metadataEnabled || allSelectedNetworksDisableMetadata;

  const hasUserData = formData.userData.trim().length > 0;
  const hasFirecrackerMetadataNetwork = networkInterfaces.some((nic) => {
    const network = networks.find((candidate) => candidate.id === nic.networkId);
    return network?.metadataEnabled && network.dhcpEnabled && network.subnet;
  });

  // Handle image selection - applies defaults directly without useEffect
  const handleImageSelect = useCallback(
    (imageId: string) => {
      setHypervisor("");
      const nextImage = readyImages.find((img) => img.id === imageId);
      if (nextImage) {
        const compatible = nextImage.compatibleHypervisors ?? [];
        setMetadataSource(
          !metadataEnabled ||
            nextImage.architecture === "arm64" ||
            (compatible.length === 1 && compatible[0] === "firecracker")
            ? "iso"
            : "imds"
        );
        setFormData((prev) => ({
          ...prev,
          imageId,
          cpu: nextImage.defaultCpu?.toString() || prev.cpu,
          // The image's defaults are in bytes, the fields in GiB.
          memory: nextImage.defaultMemory
            ? String(nextImage.defaultMemory / GIB)
            : prev.memory,
          disk: nextImage.defaultDisk
            ? String(nextImage.defaultDisk / GIB)
            : prev.disk,
        }));
      } else {
        setFormData((prev) => ({ ...prev, imageId }));
      }
    },
    [readyImages, metadataEnabled]
  );

  /** Says what is wrong and takes the user to the field, whichever tab it's on. */
  const reject = (tab: VMFormTab, fieldId: string, message: string) => {
    toast.error(message);
    setTab(tab);
    // The field only exists once its tab has rendered.
    requestAnimationFrame(() => document.getElementById(fieldId)?.focus());
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    if (poolsQuery.isLoading) {
      toast.error("Wait for storage pools to finish loading");
      return;
    }
    if (poolsQuery.error) {
      toast.error("Storage pools could not be loaded");
      return;
    }

    // Required: there is no default project to fall back to (issue #1059).
    // Without this the body would go out with the key dropped by
    // JSON.stringify and come back a 400 the user cannot act on.
    if (!projectId) {
      toast.error("Select a project first");
      return;
    }

    if (!formData.name.trim()) {
      reject("general", "name", "Please enter a VM name");
      return;
    }

    if (!formData.imageId) {
      reject("general", "image", "Please select an image");
      return;
    }

    const unassigned = networkInterfaces.findIndex((nic) => !nic.networkId);
    if (unassigned === 0) {
      reject("general", "primaryNetwork", "Please select a network");
      return;
    }
    if (unassigned > 0) {
      reject(
        "networking",
        `network-${networkInterfaces[unassigned].key}`,
        "Select a network for every interface"
      );
      return;
    }
    for (const { field, label, min } of SIZE_FIELDS) {
      const value = Number(formData[field]);
      if (!Number.isInteger(value) || value < min) {
        reject("general", field, `${label} must be a whole number, at least ${min}`);
        return;
      }
    }
    if (isQEMU) {
      for (const { field, startField, label, limit } of MAXIMUM_FIELDS) {
        if (!formData[field]) continue;
        const value = Number(formData[field]);
        const start = Number(formData[startField]);
        if (!Number.isInteger(value) || value < start || value > limit) {
          reject(
            "compute",
            field,
            `${label} must be a whole number from ${start} to ${limit}`
          );
          return;
        }
      }
    }
    if (
      isFirecracker &&
      new TextEncoder().encode(formData.cmdline.trim()).length >
        MAX_CMDLINE_BYTES
    ) {
      reject(
        "compute",
        "cmdline",
        `The kernel command line can be at most ${MAX_CMDLINE_BYTES} bytes`
      );
      return;
    }
    const invalidMTU = networkInterfaces.find((nic) => {
      if (!nic.mtu) return false;
      const mtu = Number(nic.mtu);
      return !Number.isInteger(mtu) || mtu < 68 || mtu > 65535;
    });
    if (invalidMTU) {
      reject(
        "networking",
        `mtu-${invalidMTU.key}`,
        "MTU must be a whole number from 68 to 65535"
      );
      return;
    }

    // Firecracker has no seed disk: cloud-init reaches caller user data only
    // through MMDS, on IPv4, after DHCP has configured an opted-in NIC. Mirror
    // the API guard here so the form explains an actionable configuration
    // error before submitting it.
    if (isFirecracker && hasUserData) {
      if (!metadataEnabled) {
        reject(
          "guest",
          "metadataEnabled",
          "Firecracker user data requires instance metadata"
        );
        return;
      }
      if (!hasFirecrackerMetadataNetwork) {
        reject(
          "networking",
          `network-${networkInterfaces[0].key}`,
          "Firecracker user data requires a selected network with metadata, DHCP and an IPv4 subnet"
        );
        return;
      }
    }

    const changes = metadata.checkedChanges();
    if (!changes) {
      setTab("labels");
      return;
    }

    setQuotaError(null);
    const payload = {
      ...(formData.resourceClass ? { resourceClass: formData.resourceClass } : {}),
      name: formData.name,
      hostname: formData.hostname.trim() || undefined,
      description: formData.description || undefined,
      projectId,
      environment: selectedEnvironment(currentProject, formData.environment),
      imageId: formData.imageId,
      hypervisorType: hypervisor || undefined,
      cpu: Number(formData.cpu),
      memory: Number(formData.memory) * GIB,
      disk: Number(formData.disk) * GIB,
      maxCpu:
        isQEMU && formData.maxCpu ? Number(formData.maxCpu) : undefined,
      maxMemory:
        isQEMU && formData.maxMemory
          ? Number(formData.maxMemory) * GIB
          : undefined,
      cmdline: (isFirecracker && formData.cmdline.trim()) || undefined,
      cpuType: (canChooseCPUType && formData.cpuType) || undefined,
      blockMode: isQEMU ? formData.blockMode : undefined,
      poolId: selectedPoolId || undefined,
      networkInterfaces: networkInterfaces.map((nic) => ({
        networkId: nic.networkId,
        securityGroupIds:
          !isAppleVirtualization && nic.securityGroupIds.length > 0
            ? nic.securityGroupIds
            : undefined,
        mtu: nic.mtu ? Number(nic.mtu) : undefined,
      })),
      sshPublicKey: formData.sshPublicKey.trim() || undefined,
      // Sent verbatim (no trim): the first bytes are the format header
      // cloud-init dispatches on.
      userData: formData.userData.trim() ? formData.userData : undefined,
      secureBoot: isQEMU && secureBoot,
      tpm: isQEMU && tpm,
      guestAgentEnabled: isQEMU && guestAgentEnabled,
      guestIdentityEnabled: isQEMU && guestIdentityEnabled,
      graphicsConsole: isQEMU && graphicsConsole,
      metadataEnabled: !isAppleVirtualization && metadataEnabled,
      // Keep the selected source explicit so the request matches what the
      // form showed. Paths that cannot reach IMDS record `iso`.
      metadataSource: metadataSourceForcedToISO ? "iso" as const : metadataSource,
      ...changes,
    };
    // Creation is asynchronous: the server accepts the request and returns the
    // VM with the generation it is converging on, which the MutationWatcher
    // follows and reports on completion.
    await run({
      intentKey: JSON.stringify(["POST", "/api/vms", payload]),
      request: (idempotencyKey) => vmsApi.create(payload, idempotencyKey),
      watch: {
        kind: "create",
        resourceKind: "virtual_machine",
        resourceName: formData.name,
      },
      errorMessage: "Failed to create VM",
      successMessage: `Creating VM "${formData.name}"`,
      onSuccess: () => {
        onOpenChange(false);
        onCreated?.();
        // Reset form
        setFormData({
          name: "",
          hostname: "",
          resourceClass: null,
          description: "",
          imageId: "",
          cpu: "2",
          memory: "4",
          disk: "50",
          maxCpu: "",
          maxMemory: "",
          cpuType: "",
          environment: null,
          cmdline: "",
          blockMode: "conservative",
          poolId: "",
          poolProjectId: "",
          sshPublicKey: "",
          userData: "",
        });
        setTab("general");
        metadata.reset();
        setHypervisor("");
        setSecureBoot(false);
        setTpm(false);
        setGraphicsConsole(false);
        setGuestAgentEnabled(false);
        setGuestIdentityEnabled(false);
        setMetadataEnabled(true);
        setMetadataSource("imds");
        setNetworkInterfaces([initialNIC()]);
        setQuotaError(null);
      },
      // Quota rejections surface inline with a pointer to the quotas page,
      // since resolving them means editing a quota rather than the VM form.
      onError: (message) => {
        if (/quota/i.test(message)) {
          setQuotaError(message);
          return true;
        }
        return false;
      },
    });
  };


  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent size="xl">
        <DialogHeader>
          <DialogTitle>Create Virtual Machine</DialogTitle>
          <DialogDescription>
            {currentProject
              ? `Configure your new virtual machine in ${currentProject.name}`
              : NO_PROJECT_DESCRIPTION}
          </DialogDescription>
        </DialogHeader>
        <DialogForm
          onSubmit={handleSubmit}
          disabled={isLoading}
          // Only the open tab is rendered, so the browser could check no more
          // than that one. `handleSubmit` checks them all.
          noValidate
          footer={
            <DialogSubmitFooter
              submitLabel="Create VM"
              pendingLabel="Creating..."
              isPending={isLoading}
              disabled={!projectId || poolsQuery.isLoading || !!poolsQuery.error}
              onCancel={() => {
                setQuotaError(null);
                onOpenChange(false);
              }}
            />
          }
        >
          {quotaError && (
            <div className="flex items-start gap-2 rounded-md border border-destructive/40 bg-destructive/10 p-3 text-sm text-destructive">
              <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0" />
              <p>
                {quotaError}{" "}
                <Link href="/quotas" className="font-medium underline">
                  Review resource quotas
                </Link>
              </p>
            </div>
          )}
          {poolsQuery.error && (
            <p role="alert" className="text-sm text-destructive">
              Storage pools could not be loaded; VM creation is disabled.
            </p>
          )}

          <Tabs
            value={tab}
            onValueChange={(value) => setTab(value as VMFormTab)}
            className="gap-4"
          >
            <TabsList className="h-auto w-full flex-wrap sm:h-9 sm:w-fit">
              <TabsTrigger value="general">General</TabsTrigger>
              <TabsTrigger value="compute">Compute &amp; Storage</TabsTrigger>
              <TabsTrigger value="networking">
                Networking
                {networkInterfaces.length > 1 && (
                  <span className="text-xs text-muted-foreground">
                    {networkInterfaces.length}
                  </span>
                )}
              </TabsTrigger>
              <TabsTrigger value="guest">Guest Setup</TabsTrigger>
              <TabsTrigger value="labels">Labels</TabsTrigger>
            </TabsList>

            {/* A shared minimum height keeps the dialog still between tabs. */}
            <TabsContent value="general" className={TAB_PANEL}>
              <div className="grid gap-4 sm:grid-cols-2">
                <Field id="name" label="Name">
                  <Input
                    id="name"
                    {...noAutofill}
                    placeholder="my-vm"
                    value={formData.name}
                    onChange={(e) =>
                      setFormData({ ...formData, name: e.target.value })
                    }
                    autoFocus
                  />
                </Field>
                <Field id="hostname" label="Hostname (optional)" hint="Leave blank to generate a unique DNS label from the VM name.">
                  <Input
                    id="hostname"
                    {...noAutofill}
                    value={formData.hostname}
                    onChange={(e) => setFormData({ ...formData, hostname: e.target.value })}
                  />
                </Field>
                <Field id="description" label="Description (optional)">
                  <Input
                    id="description"
                    {...noAutofill}
                    placeholder="Production web server"
                    value={formData.description}
                    onChange={(e) =>
                      setFormData({ ...formData, description: e.target.value })
                    }
                  />
                </Field>
                <VMImageSelector
                  projectId={projectId}
                  imagesLoading={imagesLoading}
                  readyImages={readyImages}
                  imageId={formData.imageId}
                  isLoading={isLoading}
                  onSelect={handleImageSelect}
                />
                {/* The first interface's network, repeated here from the
                    Networking tab so that everything required is on this one. */}
                <Field
                  id="primaryNetwork"
                  label="Network"
                  hint={
                    networks.length === 0
                      ? "This project has no networks yet. Create one before adding a VM."
                      : undefined
                  }
                  info="Security groups, MTU and more interfaces are under Networking."
                >
                  <NativeSelect
                    id="primaryNetwork"
                    value={networkInterfaces[0].networkId}
                    onChange={(event) => {
                      const networkId = event.target.value;
                      setNetworkInterfaces(([first, ...rest]) => [
                        { ...first, networkId },
                        ...rest,
                      ]);
                    }}
                    disabled={networks.length === 0}
                  >
                    <option value="" disabled>
                      Select a network
                    </option>
                    {networks
                      .filter((network) => network.id)
                      .map((network) => (
                        <option key={network.id} value={network.id!}>
                          {networkLabel(network)}
                        </option>
                      ))}
                  </NativeSelect>
                </Field>
              </div>
              <div className="grid grid-cols-2 items-end gap-4 sm:grid-cols-4">
                <Field id="cpu" label="CPU Cores">
                  <Input
                    id="cpu"
                    type="number"
                    min="1"
                    value={formData.cpu}
                    onChange={(e) =>
                      setFormData({ ...formData, cpu: e.target.value })
                    }
                  />
                </Field>
                <Field id="memory" label="Memory (GiB)">
                  <Input
                    id="memory"
                    type="number"
                    min="1"
                    value={formData.memory}
                    onChange={(e) =>
                      setFormData({ ...formData, memory: e.target.value })
                    }
                  />
                </Field>
                <Field id="disk" label="Disk (GiB)">
                  <Input
                    id="disk"
                    type="number"
                    min="10"
                    value={formData.disk}
                    onChange={(e) =>
                      setFormData({ ...formData, disk: e.target.value })
                    }
                  />
                </Field>
                <EnvironmentField
                  id="environment"
                  project={currentProject}
                  value={formData.environment}
                  onChange={(environment) =>
                    setFormData({ ...formData, environment })
                  }
                />
              </div>
              <Field
                id="sshPublicKey"
                label="SSH Public Key (optional)"
                info="cloud-init adds it for the guest's default user. Leave blank for no SSH login."
              >
                <Input
                  id="sshPublicKey"
                  placeholder="ssh-ed25519 AAAA... user@host"
                  value={formData.sshPublicKey}
                  onChange={(e) =>
                    setFormData({ ...formData, sshPublicKey: e.target.value })
                  }
                  className="font-mono text-xs md:text-xs"
                />
              </Field>
            </TabsContent>

            <TabsContent value="compute" className={TAB_PANEL}>
              <div className="grid gap-4 sm:grid-cols-2">
                <Field
                  id="hypervisor"
                  label="Hypervisor"
                  hint={
                    selectedImage
                      ? undefined
                      : "Select an image to see what can run it."
                  }
                  info={
                    isAppleVirtualization
                      ? "Needs a Mac with the same architecture as the image. Uses NAT networking and a seed ISO."
                      : "Automatic picks one that can run the selected image."
                  }
                >
                  <NativeSelect
                    id="hypervisor"
                    value={hypervisor}
                    onChange={(event) =>
                      setHypervisor(event.target.value as HypervisorType | "")
                    }
                  >
                    <option value="">Automatic</option>
                    {compatible.map((backend) => (
                      <option key={backend} value={backend}>
                        {backend === "qemu"
                          ? "QEMU"
                          : backend === "firecracker"
                            ? "Firecracker"
                            : "Apple Virtualization (macOS)"}
                      </option>
                    ))}
                  </NativeSelect>
                </Field>
                <WorkloadResourceClassField
                  value={formData.resourceClass}
                  onChange={(resourceClass) =>
                    setFormData((current) => ({ ...current, resourceClass }))
                  }
                  backend={isQEMU ? "qemuVM" : null}
                  disabled={isLoading}
                />
                <Field
                  id="vmStoragePool"
                  label="Boot storage pool"
                  hint={
                    selectedPool?.mode === "ceph"
                      ? undefined
                      : "The boot disk stays on the agent that creates it."
                  }
                  info={
                    selectedPool?.mode === "ceph"
                      ? "Any host at this site that uses the Ceph cluster can start the VM."
                      : undefined
                  }
                >
                  <NativeSelect
                    id="vmStoragePool"
                    value={selectedPoolId}
                    onChange={(event) =>
                      setFormData((current) => ({
                        ...current,
                        poolId: event.target.value,
                        poolProjectId: projectId ?? "",
                      }))
                    }
                    disabled={poolsQuery.isLoading || !!poolsQuery.error}
                  >
                    <option value="">
                      {poolsQuery.isLoading
                        ? "Loading storage pools..."
                        : "Default local pool"}
                    </option>
                    {selectablePools.map((pool) => (
                      <option key={pool.id} value={pool.id}>
                        {pool.name}
                        {pool.mode === "ceph"
                          ? ` · Ceph ${pool.cephPoolName}/${pool.cephNamespace}`
                          : ""}
                      </option>
                    ))}
                  </NativeSelect>
                </Field>
                <Field
                  id="vmBlockMode"
                  label="Boot-disk QEMU I/O mode"
                  hint={isQEMU ? undefined : "Available only for QEMU."}
                  info="Direct I/O is used only where the storage supports it."
                >
                  <NativeSelect
                    id="vmBlockMode"
                    value={formData.blockMode}
                    onChange={(event) =>
                      setFormData({
                        ...formData,
                        blockMode: event.target.value as VolumeBlockMode,
                      })
                    }
                    disabled={!isQEMU}
                  >
                    <option value="conservative">Conservative (default)</option>
                    <option value="direct">Direct I/O when supported</option>
                    <option value="cachedShared">Cached shared base</option>
                  </NativeSelect>
                </Field>
              </div>
              {isFirecracker ? (
                <Field
                  id="cmdline"
                  label="Kernel command line (optional)"
                  info={
                    selectedImage?.defaultCmdline
                      ? "Replaces the image's own command line, shown here until you type."
                      : "Replaces the default, shown here until you type."
                  }
                >
                  <Input
                    id="cmdline"
                    placeholder={
                      selectedImage?.defaultCmdline || FIRECRACKER_CMDLINE
                    }
                    value={formData.cmdline}
                    onChange={(e) =>
                      setFormData({ ...formData, cmdline: e.target.value })
                    }
                    className="font-mono text-xs md:text-xs"
                    spellCheck={false}
                  />
                </Field>
              ) : (
                <div className="grid gap-4 sm:grid-cols-3">
                  <Field
                    id="maxCpu"
                    label="Maximum CPU (optional)"
                    hint={
                      isQEMU
                        ? "The most it can grow to while running."
                        : "Only QEMU VMs can grow while running."
                    }
                  >
                    <Input
                      id="maxCpu"
                      type="number"
                      min={formData.cpu}
                      placeholder={`${formData.cpu} (no room to grow)`}
                      value={isQEMU ? formData.maxCpu : ""}
                      onChange={(e) =>
                        setFormData({ ...formData, maxCpu: e.target.value })
                      }
                      disabled={!isQEMU}
                    />
                  </Field>
                  <Field
                    id="maxMemory"
                    label="Maximum memory (GiB, optional)"
                    hint={
                      isQEMU
                        ? "The host sets all of this aside."
                        : "Only QEMU VMs can grow while running."
                    }
                  >
                    <Input
                      id="maxMemory"
                      type="number"
                      min={formData.memory}
                      placeholder={`${formData.memory} (no room to grow)`}
                      value={isQEMU ? formData.maxMemory : ""}
                      onChange={(e) =>
                        setFormData({ ...formData, maxMemory: e.target.value })
                      }
                      disabled={!isQEMU}
                    />
                  </Field>
                  <Field
                    id="cpuType"
                    label="CPU type"
                    hint={
                      canChooseCPUType
                        ? "What the guest sees and where it can move."
                        : "Always the host's CPU for these VMs."
                    }
                  >
                    <VMCPUTypeSelect
                      id="cpuType"
                      projectId={projectId}
                      value={
                        canChooseCPUType ? formData.cpuType : HOST_CPU_TYPE
                      }
                      onValueChange={(cpuType) =>
                        setFormData({ ...formData, cpuType })
                      }
                      allowDefault
                      disabled={!canChooseCPUType}
                    />
                  </Field>
                </div>
              )}
              <VMHardwareFields
                isLoading={isLoading}
                isQEMU={isQEMU}
                secureBoot={secureBoot}
                setSecureBoot={setSecureBoot}
                tpm={tpm}
                setTpm={setTpm}
                graphicsConsole={graphicsConsole}
                setGraphicsConsole={setGraphicsConsole}
              />
            </TabsContent>

            <TabsContent value="networking" className={TAB_PANEL}>
              <VMNetworkInterfacesFields
                isLoading={isLoading}
                nativeNAT={isAppleVirtualization}
                networkInterfaces={networkInterfaces}
                setNetworkInterfaces={setNetworkInterfaces}
                networks={networks}
                securityGroups={securityGroups}
                securityGroupsFailed={securityGroupsFailed}
              />
            </TabsContent>

            <TabsContent value="guest" className={TAB_PANEL}>
              <VMGuestOptionsFields
                isLoading={isLoading}
                isFirecracker={isFirecracker}
                isAppleVirtualization={isAppleVirtualization}
                metadataEnabled={!isAppleVirtualization && metadataEnabled}
                setMetadataEnabled={setMetadataEnabled}
                metadataSource={metadataSource}
                setMetadataSource={setMetadataSource}
                metadataSourceForcedToISO={metadataSourceForcedToISO}
                allSelectedNetworksDisableMetadata={allSelectedNetworksDisableMetadata}
                selectedImage={selectedImage}
                guestAgentEnabled={guestAgentEnabled}
                setGuestAgentEnabled={setGuestAgentEnabled}
                guestIdentityEnabled={guestIdentityEnabled}
                setGuestIdentityEnabled={setGuestIdentityEnabled}
                userData={formData.userData}
                onUserDataChange={(userData) =>
                  setFormData({ ...formData, userData })
                }
              />
            </TabsContent>

            {/* Always there, because it fills in the user's own labels. */}
            <TabsContent
              value="labels"
              forceMount
              className={cn(TAB_PANEL, "data-[state=inactive]:hidden")}
            >
              <MetadataFields
                draft={metadata}
                node={projectNode(projectId)}
                note="The guest can read them as instance tags."
              />
            </TabsContent>
          </Tabs>
        </DialogForm>
      </DialogContent>
    </Dialog>
  );
}
