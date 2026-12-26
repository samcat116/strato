"use client";

import { useState, type ReactNode } from "react";
import Link from "next/link";
import { ArrowLeft, Plus, Trash2 } from "lucide-react";
import { toast } from "sonner";
import { Button } from "@/components/ui/button";
import { CopyButton } from "@/components/ui/copy-button";
import { Input } from "@/components/ui/input";
import { RowAction } from "@/components/ui/row-action";
import { Switch } from "@/components/ui/switch";
import { errorMessage } from "@/lib/errors";
import { usePermissions } from "@/lib/hooks";
import {
  useCreateServiceAccountRegistration,
  useDeleteServiceAccount,
  useDeleteServiceAccountRegistration,
} from "@/lib/hooks/use-project-integrations";
import {
  useCertificateIssuer,
  useRevokeIdentity,
  useSetCertificate,
} from "@/lib/hooks/use-workload-identity";
import { useAuth } from "@/providers";
import { confirmAction } from "@/providers/confirmation-provider";
import type { Project } from "@/lib/api/projects";
import type { WorkloadIdentity } from "@/types/api";
import { IdentityRoles } from "./identity-roles";
import { identityPlace } from "./identity";

/** Everything about one identity, and what the viewer may change about it. */
export function IdentityDetail({
  organizationId,
  identity,
  problem,
  projects,
  onClose,
}: {
  organizationId: string;
  identity: WorkloadIdentity;
  problem: string | undefined;
  projects: Project[];
  onClose: () => void;
}) {
  const isAccount = identity.kind === "service_account";
  const isGuest = identity.kind === "vm" || identity.kind === "sandbox";

  return (
    <div className="space-y-7 text-sm">
      <div>
        <Button
          variant="ghost"
          size="sm"
          className="-ml-3 mb-3 lg:hidden"
          onClick={onClose}
        >
          <ArrowLeft />
          All Identities
        </Button>
        <h2 className="text-xl font-semibold break-words text-foreground">
          {isGuest ? (
            <Link
              href={`/${identity.kind === "vm" ? "vms" : "sandboxes"}/${identity.resourceId}`}
              className="hover:text-info"
            >
              {identity.name}
            </Link>
          ) : (
            identity.name
          )}
        </h2>
        <p className="text-muted-foreground">
          {identityPlace(identity)}
          {identity.hostName && (
            <>
              , on{" "}
              <Link href={`/agents/${identity.hostId}`} className="hover:text-info">
                {identity.hostName}
              </Link>
            </>
          )}
        </p>
        {identity.description && <p className="mt-2">{identity.description}</p>}
      </div>

      <Section title="What it can do in Strato">
        <IdentityRoles identity={identity} projects={projects} />
        {identity.group === "access" && (
          <p className="text-xs text-muted-foreground">
            Some of Strato&apos;s API only accepts people so far, whatever the role
            says.
          </p>
        )}
      </Section>

      {isAccount ? (
        <AccountNames identity={identity} />
      ) : (
        <Section title="How it proves who it is">
          {identity.spiffeIds.map(({ registrationId, spiffeId }) => (
            <SpiffeId
              key={registrationId}
              label={identity.certificateSpiffeId ? "To Strato" : "SPIFFE ID"}
              value={spiffeId}
            />
          ))}
          {identity.certificateSpiffeId && (
            <SpiffeId
              label="To your other services"
              value={identity.certificateSpiffeId}
            />
          )}
        </Section>
      )}

      {isGuest && (
        <Certificate
          organizationId={organizationId}
          identity={identity}
          problem={problem}
        />
      )}
      <Removal identity={identity} onRemoved={onClose} />
    </div>
  );
}

function Section({
  title,
  action,
  children,
}: {
  title: string;
  action?: ReactNode;
  children: ReactNode;
}) {
  return (
    <section className="space-y-2">
      <div className="flex items-center justify-between gap-3">
        <h3 className="font-semibold text-foreground">{title}</h3>
        {action}
      </div>
      {children}
    </section>
  );
}

function SpiffeId({
  label,
  value,
  children,
}: {
  label?: string;
  value: string;
  children?: ReactNode;
}) {
  return (
    <div className="border-b border-border pb-2">
      {label && <p className="text-xs text-muted-foreground">{label}</p>}
      <div className="flex items-start gap-1">
        <code className="min-w-0 flex-1 text-xs leading-5 break-all">{value}</code>
        <CopyButton
          value={value}
          label="Copy SPIFFE ID"
          toastMessage="SPIFFE ID copied"
          className="-my-1"
        />
        {children}
      </div>
    </div>
  );
}

/** The SPIFFE IDs that may act as a service account. */
function AccountNames({ identity }: { identity: WorkloadIdentity }) {
  const [adding, setAdding] = useState(false);
  const [spiffeId, setSpiffeId] = useState("");
  const create = useCreateServiceAccountRegistration(identity.id);
  const remove = useDeleteServiceAccountRegistration(identity.id);
  const { permissions } = usePermissions(
    identity.projectId
      ? [
          {
            key: "set_policy",
            action: "iam:setPolicy",
            node: { type: "project", id: identity.projectId },
          },
        ]
      : []
  );

  const handleAdd = async () => {
    try {
      await create.mutateAsync(spiffeId.trim());
      toast.success("SPIFFE ID added");
      setSpiffeId("");
      setAdding(false);
    } catch (error) {
      toast.error(errorMessage(error, "Failed to add the SPIFFE ID"));
    }
  };

  const handleRemove = async (registrationId: string, name: string) => {
    const confirmed = await confirmAction({
      title: "Remove SPIFFE ID",
      description: `Remove ${name}? Whatever signs in with it can no longer act as ${identity.name}.`,
      confirmLabel: "Remove",
    });
    if (!confirmed) return;
    try {
      await remove.mutateAsync(registrationId);
      toast.success("SPIFFE ID removed");
    } catch (error) {
      toast.error(errorMessage(error, "Failed to remove the SPIFFE ID"));
    }
  };

  return (
    <Section title="Who can act as it">
      {identity.spiffeIds.map(({ registrationId, spiffeId: name }) => (
        <SpiffeId key={registrationId} value={name}>
          {permissions.set_policy && (
            <RowAction
              icon={Trash2}
              label={`Remove ${name}`}
              title="Remove"
              destructive
              busy={remove.isPending && remove.variables === registrationId}
              onClick={() => void handleRemove(registrationId, name)}
            />
          )}
        </SpiffeId>
      ))}
      {identity.spiffeIds.length === 0 && (
        <p className="text-warning">No SPIFFE ID, so nothing can use it.</p>
      )}
      {permissions.set_policy &&
        (adding ? (
          <form
            className="space-y-2"
            onSubmit={(event) => {
              event.preventDefault();
              void handleAdd();
            }}
          >
            <Input
              aria-label="New SPIFFE ID"
              placeholder="spiffe://example.org/ci/deploy"
              className="font-mono text-xs"
              value={spiffeId}
              onChange={(event) => setSpiffeId(event.target.value)}
              disabled={create.isPending}
              required
              autoFocus
            />
            <div className="flex gap-2">
              <Button type="submit" size="sm" disabled={create.isPending}>
                Add SPIFFE ID
              </Button>
              <Button
                type="button"
                size="sm"
                variant="ghost"
                disabled={create.isPending}
                onClick={() => setAdding(false)}
              >
                Cancel
              </Button>
            </div>
          </form>
        ) : (
          <Button
            variant="ghost"
            size="sm"
            className="-ml-3"
            onClick={() => setAdding(true)}
          >
            <Plus />
            Add SPIFFE ID
          </Button>
        ))}
    </Section>
  );
}

function Certificate({
  organizationId,
  identity,
  problem,
}: {
  organizationId: string;
  identity: WorkloadIdentity;
  problem: string | undefined;
}) {
  const isVM = identity.kind === "vm";
  const isOn = !!identity.certificateSpiffeId;
  const issuer = useCertificateIssuer(organizationId);
  const set = useSetCertificate();
  const { permissions } = usePermissions(
    identity.resourceId
      ? [
          {
            key: "update",
            action: isVM ? "vm:update" : "sandbox:update",
            node: {
              type: isVM ? "virtual_machine" : "sandbox",
              id: identity.resourceId,
            },
          },
        ]
      : []
  );
  // Turning it off has to work even where it could not be turned on.
  const obstacle = isOn
    ? undefined
    : isVM && !identity.guestIdentityEnabled
      ? "This VM was created without the identity daemon, so it can't get a certificate. A new VM can have it."
      : issuer.data && !issuer.data.available
        ? "This installation has no key service to sign certificates."
        : undefined;

  const handleChange = async () => {
    try {
      await set.mutateAsync({ identity, enabled: !isOn });
      toast.success(
        isOn
          ? `${identity.name} gets no new certificates`
          : `${identity.name} will get a certificate`
      );
    } catch (error) {
      toast.error(errorMessage(error, "Failed to change the certificate"));
    }
  };

  return (
    <Section
      title="Certificate"
      action={
        permissions.update ? (
          <Switch
            checked={isOn}
            aria-label="Certificate"
            disabled={set.isPending || !!obstacle}
            onClick={() => void handleChange()}
          />
        ) : (
          <span>{isOn ? "On" : "Off"}</span>
        )
      }
    >
      {isOn && problem && <p className="text-warning">{problem}.</p>}
      <p className="text-muted-foreground">
        {isOn
          ? identity.certificateNameOutdated
            ? "Its project moved here from another organization. Turn this off and on again for a certificate from this one."
            : "A short-lived certificate that renews itself, for mTLS with your other services."
          : (obstacle ?? "Off. Turn it on for mTLS with your other services.")}
      </p>
    </Section>
  );
}

function Removal({
  identity,
  onRemoved,
}: {
  identity: WorkloadIdentity;
  onRemoved: () => void;
}) {
  const { user } = useAuth();
  const revoke = useRevokeIdentity();
  const deleteAccount = useDeleteServiceAccount();
  const isAccount = identity.kind === "service_account";
  const guest = identity.kind === "vm" ? "VM" : identity.kind === "sandbox" ? "sandbox" : undefined;
  const { permissions } = usePermissions(
    isAccount
      ? [
          {
            key: "delete",
            action: "serviceaccount:delete",
            node: { type: "service_account", id: identity.id },
          },
        ]
      : []
  );
  if (isAccount ? !permissions.delete : !user?.isSystemAdmin) return null;

  const label = isAccount ? "Delete Service Account" : "Revoke Identity";
  const consequence = guest
    ? `Permanent. This ${guest} can't get another one.`
    : "Permanent. Whatever uses it loses its access.";

  const handleRemove = async () => {
    const confirmed = await confirmAction({
      title: isAccount ? "Delete service account" : "Revoke identity",
      description: guest
        ? `Revoke the identity of ${identity.name}? It loses its roles and its certificate for good. To give this ${guest} an identity again, you would have to replace it.`
        : `${isAccount ? "Delete" : "Revoke"} ${identity.name}? Whatever uses it loses its access immediately.`,
      confirmLabel: isAccount ? "Delete" : "Revoke",
    });
    if (!confirmed) return;
    try {
      await (isAccount ? deleteAccount : revoke).mutateAsync(identity.id);
      toast.success(
        isAccount ? `${identity.name} deleted` : `The identity of ${identity.name} is revoked`
      );
      onRemoved();
    } catch (error) {
      toast.error(errorMessage(error, "Failed to remove the identity"));
    }
  };

  return (
    <section className="border-t border-border pt-4">
      <Button
        variant="outline"
        className="text-destructive hover:text-destructive"
        disabled={revoke.isPending || deleteAccount.isPending}
        onClick={() => void handleRemove()}
      >
        {label}
      </Button>
      <p className="mt-2 text-xs text-muted-foreground">{consequence}</p>
    </section>
  );
}
