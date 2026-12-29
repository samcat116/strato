"use client";

import { useState } from "react";
import { Pencil } from "lucide-react";

import { Button } from "@/components/ui/button";
import { Card, CardAction, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { MetadataDialog } from "./metadata-dialog";
import { MetadataPairs } from "./metadata-fields";
import type { MetadataTarget } from "./metadata-target";

/** The labels and annotations on a resource's own page. */
export function MetadataCard({
  target,
  onSaved,
}: {
  target: MetadataTarget;
  onSaved?: () => void;
}) {
  const [editing, setEditing] = useState(false);
  const { permissions } = usePermissions([
    { key: "update", action: target.action, node: target.node },
  ]);

  return (
    <Card>
      <CardHeader>
        <CardTitle className="text-lg font-semibold">Labels and Annotations</CardTitle>
        {permissions.update && (
          <CardAction>
            <Button variant="outline" size="sm" onClick={() => setEditing(true)}>
              <Pencil className="h-4 w-4" />
              Edit Labels
            </Button>
          </CardAction>
        )}
      </CardHeader>
      <CardContent className="grid gap-4 md:grid-cols-2">
        <MetadataPairs kind="labels" pairs={target.metadata.labels} />
        <MetadataPairs
          kind="annotations"
          pairs={target.metadata.annotations}
          note={target.annotationsNote}
        />
      </CardContent>
      {editing && (
        <MetadataDialog target={target} onClose={() => setEditing(false)} onSaved={onSaved} />
      )}
    </Card>
  );
}
