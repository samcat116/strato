"use client";

import { Field } from "@/components/ui/field";
import { NativeSelect } from "@/components/ui/native-select";
import { usePermissions } from "@/lib/hooks";
import type { FolderRow } from "./folder-tree";

/**
 * Pick where a folder goes: the top level or another folder. Lists only the
 * places the viewer may add a folder to, plus the current one.
 */
export function FolderLocationSelect({
  id,
  label,
  organizationId,
  organizationName,
  rows,
  currentParentId,
  value,
  onChange,
}: {
  id: string;
  label: string;
  organizationId: string;
  organizationName: string;
  rows: FolderRow[];
  /** The place selected at first; empty for the top level. */
  currentParentId: string;
  value: string;
  onChange: (parentId: string) => void;
}) {
  const { permissions } = usePermissions([
    {
      key: "",
      action: "folder:create",
      node: { type: "organization", id: organizationId },
    },
    ...rows.map(({ folder }) => ({
      key: folder.id,
      action: "folder:create",
      node: { type: "organizational_unit" as const, id: folder.id },
    })),
  ]);
  const places = [
    { id: "", path: `${organizationName} (top level)` },
    ...rows.map(({ folder, path }) => ({ id: folder.id, path })),
  ].filter((place) => permissions[place.id] || place.id === currentParentId);

  return (
    <Field id={id} label={label}>
      <NativeSelect
        id={id}
        value={value}
        onChange={(event) => onChange(event.target.value)}
      >
        {places.map((place) => (
          <option key={place.id} value={place.id}>
            {place.path}
          </option>
        ))}
      </NativeSelect>
    </Field>
  );
}
