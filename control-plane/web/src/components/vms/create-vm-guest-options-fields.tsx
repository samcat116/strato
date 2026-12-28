"use client";

import type { Dispatch, SetStateAction } from "react";
import { CheckboxField } from "@/components/ui/checkbox-field";
import { Field } from "@/components/ui/field";
import { NativeSelect } from "@/components/ui/native-select";
import { Textarea } from "@/components/ui/textarea";
import type { Image, MetadataSource } from "@/types/api";

interface VMGuestOptionsFieldsProps {
  isLoading: boolean;
  isFirecracker: boolean;
  isAppleVirtualization?: boolean;
  metadataEnabled: boolean;
  setMetadataEnabled: Dispatch<SetStateAction<boolean>>;
  metadataSource: MetadataSource;
  setMetadataSource: Dispatch<SetStateAction<MetadataSource>>;
  metadataSourceForcedToISO: boolean;
  allSelectedNetworksDisableMetadata: boolean;
  selectedImage?: Image;
  guestAgentEnabled: boolean;
  setGuestAgentEnabled: Dispatch<SetStateAction<boolean>>;
  guestIdentityEnabled: boolean;
  setGuestIdentityEnabled: Dispatch<SetStateAction<boolean>>;
  userData: string;
  onUserDataChange: (value: string) => void;
}

/** What the guest does at first boot, and what it can reach afterwards. */
export function VMGuestOptionsFields({
  isLoading,
  isFirecracker,
  isAppleVirtualization = false,
  metadataEnabled,
  setMetadataEnabled,
  metadataSource,
  setMetadataSource,
  metadataSourceForcedToISO,
  allSelectedNetworksDisableMetadata,
  selectedImage,
  guestAgentEnabled,
  setGuestAgentEnabled,
  guestIdentityEnabled,
  setGuestIdentityEnabled,
  userData,
  onUserDataChange,
}: VMGuestOptionsFieldsProps) {
  return (
    <div className="grid gap-x-6 gap-y-4 sm:grid-cols-2">
      <div className="space-y-4">
        <Field
          id="metadataSource"
          label="Guest bootstrap source"
          info={bootstrapSourceInfo({
            isFirecracker,
            isAppleVirtualization,
            metadataEnabled,
            metadataSource,
            allSelectedNetworksDisableMetadata,
            selectedImage,
          })}
        >
          <NativeSelect
            id="metadataSource"
            value={metadataSourceForcedToISO ? "iso" : metadataSource}
            onChange={(e) =>
              setMetadataSource(e.target.value as MetadataSource)
            }
            disabled={isLoading || metadataSourceForcedToISO}
          >
            <option value="imds">
              Instance metadata service (x86 QEMU default)
            </option>
            <option value="iso">
              {isFirecracker ? "Firecracker MMDS" : "Seed ISO"}
            </option>
          </NativeSelect>
        </Field>

        <CheckboxField
          id="metadataEnabled"
          label="Serve instance metadata to this VM"
          checked={!isAppleVirtualization && metadataEnabled}
          onCheckedChange={(enabled) => {
            setMetadataEnabled(enabled);
            if (!enabled) setMetadataSource("iso");
          }}
          disabled={isLoading || isAppleVirtualization}
          hint={
            isAppleVirtualization
              ? "Not available for Apple NAT guests."
              : undefined
          }
          info={
            isAppleVirtualization
              ? "The seed ISO still supplies guest bootstrap data."
              : "Lets the guest read its configuration and identity from 169.254.169.254. Turn it off to deny the service outright, whatever its security groups allow. You can change this later."
          }
        />

        <CheckboxField
          id="guestAgentEnabled"
          label="Install Strato guest agent (root command execution)"
          checked={
            !isFirecracker && !isAppleVirtualization && guestAgentEnabled
          }
          onCheckedChange={setGuestAgentEnabled}
          disabled={isLoading || isFirecracker || isAppleVirtualization}
          info={
            <>
              Runs a checksum-verified agent as a root systemd daemon, so
              authorized Strato users can run commands in this VM. Needs
              Linux on QEMU, cloud-init, Python 3, systemd and HTTPS access to
              GitHub; without them it can&apos;t install. It is added to the
              first-boot user data, where the guest can see it, and yours is
              kept. No automatic updates.
            </>
          }
          hint="Can't be changed after creation."
        />

        <CheckboxField
          id="guestIdentityEnabled"
          label="Install Strato identity daemon (SPIFFE certificates)"
          checked={
            !isFirecracker && !isAppleVirtualization && guestIdentityEnabled
          }
          onCheckedChange={setGuestIdentityEnabled}
          disabled={isLoading || isFirecracker || isAppleVirtualization}
          info={
            <>
              Lets any program in this VM get the VM&apos;s SPIFFE certificate
              from <code>/run/spire/sockets/agent.sock</code>. It has the same
              requirements as the guest agent, but runs without root. The
              first-boot user data never contains a key or certificate.
            </>
          }
          hint="Can't be changed after creation."
        />
      </div>

      <Field
        id="userData"
        className="flex flex-col"
        label={
          <span>
            Cloud-init user data{" "}
            <span className="font-normal text-muted-foreground">
              (optional)
            </span>
          </span>
        }
        info={
          <>
            {isFirecracker
              ? "Delivered through Firecracker MMDS. The rootfs must include cloud-init with its EC2 datasource, and the kernel command line must not disable it."
              : "Runs in the guest at first boot."}{" "}
            Accepts any cloud-init format: <code>#cloud-config</code>, a{" "}
            <code>#!</code> script, <code>#include</code>, a Jinja template, or
            MIME multipart.
          </>
        }
      >
        <Textarea
          id="userData"
          placeholder={
            "#cloud-config\npackages:\n  - nginx\nruncmd:\n  - systemctl enable --now nginx"
          }
          value={userData}
          onChange={(e) => onUserDataChange(e.target.value)}
          rows={8}
          spellCheck={false}
          disabled={isLoading}
          className="flex-1 resize-none font-mono text-xs md:text-xs"
        />
      </Field>
    </div>
  );
}

function bootstrapSourceInfo({
  isFirecracker,
  isAppleVirtualization,
  metadataEnabled,
  metadataSource,
  allSelectedNetworksDisableMetadata,
  selectedImage,
}: Pick<
  VMGuestOptionsFieldsProps,
  | "isFirecracker"
  | "isAppleVirtualization"
  | "metadataEnabled"
  | "metadataSource"
  | "allSelectedNetworksDisableMetadata"
  | "selectedImage"
>) {
  if (isAppleVirtualization) {
    return "Apple Virtualization always uses the seed ISO for the hostname, SSH keys, and user data.";
  }
  if (isFirecracker) {
    return "Firecracker has no seed disk. It serves EC2-compatible metadata from MMDS, so a selected network must have both metadata and DHCP on.";
  }
  if (!metadataEnabled) {
    return "The seed ISO is used while instance metadata is off for this VM.";
  }
  if (allSelectedNetworksDisableMetadata) {
    return "The seed ISO is used because none of the selected networks publish instance metadata.";
  }
  if (selectedImage?.architecture === "arm64" && metadataSource === "iso") {
    return "ARM64 QEMU defaults to the seed ISO until it has an equivalent NoCloudNet discovery hint.";
  }
  if (metadataSource === "imds") {
    return "Where cloud-init reads the hostname, SSH keys, and user data. A small ISO gets the guest online; the rest comes from 169.254.169.254.";
  }
  return "Writes everything to an ISO that can't change later. Use it when the guest can't reach the metadata service.";
}
