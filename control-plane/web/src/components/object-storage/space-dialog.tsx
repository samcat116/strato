"use client";

import { useState } from "react";
import { useQueries } from "@tanstack/react-query";

import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { objectStorageApi, type ObjectStorageSpace } from "@/lib/api/object-storage";
import { objectStorageGatewayQuery } from "@/lib/hooks/use-object-storage";
import type { Site } from "@/types/api";

/** Reserves space for a project at a site, or changes how much it has. */
export function SpaceDialog({
  space,
  projectId,
  projectName,
  taken,
  sites,
  onClose,
  onSaved,
}: {
  /** The space to change; omit to reserve some at another site. */
  space?: ObjectStorageSpace;
  projectId: string;
  projectName: string;
  /** Sites where the project has space already. */
  taken: string[];
  sites: Site[];
  onClose: () => void;
  onSaved: () => void;
}) {
  const [siteId, setSiteId] = useState(space?.siteId ?? "");
  const [size, setSize] = useState(space?.reservedGB ?? 0);
  const candidates = space ? [] : sites.filter(({ id }) => !taken.includes(id));
  const { withGateway, isLoading } = useQueries({
    queries: candidates.map(({ id }) => objectStorageGatewayQuery(id)),
    combine: (results) => ({
      // One that can't be asked about may still have a gateway.
      withGateway: candidates.filter((_, index) => results[index]?.data !== null),
      isLoading: results.some((result) => result.isLoading),
    }),
  });
  const noSites = !space && !isLoading && withGateway.length === 0;

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title={space ? "Change Reserved Space" : "Reserve Space"}
      description={`All of it counts against the quota of ${projectName}, used or not.`}
      submitLabel={space ? "Save Changes" : "Reserve Space"}
      disabled={!siteId || !size || size === space?.reservedGB}
      onSubmit={async () => {
        await objectStorageApi.reserve(projectId, siteId, size);
        onSaved();
      }}
      successMessage={space ? "Reserved space changed" : "Reserving space"}
      errorFallback="Failed to reserve space"
    >
      {!space && (
        <Field
          id="space-site"
          label="Site"
          hint={
            isLoading
              ? "Looking for sites with an S3 gateway…"
              : noSites
                ? "No other site has an S3 gateway. A site administrator can register one on the Sites page."
                : undefined
          }
        >
          <NativeSelect
            id="space-site"
            value={siteId}
            onChange={(event) => setSiteId(event.target.value)}
            disabled={isLoading || noSites}
            required
          >
            <option value="">Select a site</option>
            {!isLoading &&
              withGateway.map((site) => (
                <option key={site.id} value={site.id}>
                  {site.name}
                </option>
              ))}
          </NativeSelect>
        </Field>
      )}
      <Field
        id="space-size"
        label="Size (GiB)"
        hint={
          space && size > 0 && size < space.reservedGB
            ? "If more than this is stored already, new objects are refused until it fits."
            : undefined
        }
      >
        <Input
          id="space-size"
          type="number"
          min={1}
          step={1}
          value={size || ""}
          onChange={(event) => setSize(Number(event.target.value))}
          required
        />
      </Field>
    </FormDialog>
  );
}
