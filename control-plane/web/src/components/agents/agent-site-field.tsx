"use client";

import { useState } from "react";

import { Button } from "@/components/ui/button";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { NativeSelect } from "@/components/ui/native-select";
import { sitesApi } from "@/lib/api/sites";
import { useInvalidateAgents, usePermissions, useSites } from "@/lib/hooks";
import type { Agent, Site } from "@/types/api";

function MoveAgentDialog({
  agent,
  sites,
  onClose,
}: {
  agent: Agent;
  /** Sites the agent could move to. */
  sites: Site[];
  onClose: () => void;
}) {
  const [siteId, setSiteId] = useState("");
  const invalidateAgents = useInvalidateAgents();
  const { permissions } = usePermissions(
    sites.map((site) => ({
      key: site.id,
      action: "site:manage",
      node: { type: "site" as const, id: site.id },
    }))
  );
  const allowed = sites.filter((site) => permissions[site.id]);

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title="Change Site"
      description={`${agent.name} joins the new site's network. It can't be hosting any VMs or sandboxes when it moves.`}
      submitLabel="Change Site"
      pendingLabel="Moving…"
      disabled={!siteId}
      onSubmit={async () => {
        await sitesApi.assignAgent(siteId, agent.id);
        invalidateAgents();
      }}
      successMessage={`${agent.name} moved`}
      errorFallback="Failed to change site"
    >
      <Field
        id="agent-site"
        label="Site"
        hint={
          allowed.length === 0
            ? "There is no other site you can manage."
            : undefined
        }
      >
        <NativeSelect
          id="agent-site"
          value={siteId}
          onChange={(event) => setSiteId(event.target.value)}
          required
        >
          <option value="">Select a site</option>
          {allowed.map((site) => (
            <option key={site.id} value={site.id}>
              {site.name}
            </option>
          ))}
        </NativeSelect>
      </Field>
    </FormDialog>
  );
}

/** The agent's site, with a way to move it. */
export function AgentSiteField({ agent }: { agent: Agent }) {
  const { data: sites = [] } = useSites();
  const [moving, setMoving] = useState(false);
  const { permissions } = usePermissions([
    {
      key: "manage",
      action: "agent:manage",
      node: { type: "agent", id: agent.id },
    },
  ]);
  const isCurrent = (site: Site) =>
    site.id.toLowerCase() === agent.siteId.toLowerCase();

  return (
    <div>
      <p className="text-muted-foreground">Site</p>
      <p className="flex items-center gap-2 text-foreground">
        {sites.find(isCurrent)?.name ?? agent.siteId}
        {permissions.manage && (
          <Button
            size="sm"
            variant="link"
            className="h-auto p-0"
            onClick={() => setMoving(true)}
          >
            Change
          </Button>
        )}
      </p>
      {moving && (
        <MoveAgentDialog
          agent={agent}
          sites={sites.filter((site) => !isCurrent(site))}
          onClose={() => setMoving(false)}
        />
      )}
    </div>
  );
}
