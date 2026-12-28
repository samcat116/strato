"use client";

import { useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { useHierarchy } from "@/lib/hooks";
import { useOrganization, useProjectContext } from "@/providers";
import type { IAMNode, IAMNodeType } from "@/types/api";
import {
  NODE_TYPE_LABELS,
  hierarchyOptions,
  isHierarchyNodeType,
  nodeOptionsRequest,
} from "./iam-nodes";

const ENTER_ID = "enter-id";

/**
 * Picks a resource by type and name. Resources elsewhere, and types that can't
 * be listed, are reached by entering their ID.
 */
export function NodePicker({
  node,
  prefix = "who",
  onChange,
}: {
  node: IAMNode;
  prefix?: string;
  /** `name` is absent when only the ID is known. */
  onChange: (node: IAMNode, name?: string) => void;
}) {
  const { currentOrg } = useOrganization();
  const { currentProject } = useProjectContext();
  const [enterId, setEnterId] = useState(false);
  const scope = {
    organizationId: currentOrg?.id,
    projectId: currentProject?.id,
  };
  const request = nodeOptionsRequest(node.type, scope);
  const listQuery = useQuery({
    queryKey: ["iam-node-options", node.type, scope],
    queryFn: ({ signal }) => request!(signal),
    enabled: !!request,
  });
  const hierarchyQuery = useHierarchy(currentOrg?.id);
  const hierarchyType = isHierarchyNodeType(node.type) ? node.type : null;
  const { isLoading, isError } = hierarchyType ? hierarchyQuery : listQuery;
  const listed = hierarchyType
    ? hierarchyQuery.data &&
      hierarchyOptions(hierarchyQuery.data.organization)[hierarchyType]
    : listQuery.data;
  const options = listed ?? [];
  const canList = hierarchyType ? !!currentOrg : !!request;
  const typesId = enterId || !canList || isError;

  return (
    <>
      <Field id={prefix + "-node-type"} label="Resource type">
        <NativeSelect
          id={prefix + "-node-type"}
          value={node.type}
          onChange={(event) => {
            setEnterId(false);
            onChange({ type: event.target.value as IAMNodeType, id: "" });
          }}
        >
          {Object.entries(NODE_TYPE_LABELS).map(([type, label]) => (
            <option key={type} value={type}>
              {label}
            </option>
          ))}
        </NativeSelect>
      </Field>
      {typesId ? (
        <Field id={prefix + "-node-id"} label={`${NODE_TYPE_LABELS[node.type]} ID`}>
          <Input
            id={prefix + "-node-id"}
            value={node.id}
            onChange={(event) =>
              onChange({ ...node, id: event.target.value.trim() })
            }
            placeholder="00000000-0000-0000-0000-000000000000"
            className="font-mono"
            required
          />
        </Field>
      ) : (
        <Field id={prefix + "-node"} label={NODE_TYPE_LABELS[node.type]}>
          <NativeSelect
            id={prefix + "-node"}
            value={node.id}
            onChange={(event) => {
              const id = event.target.value;
              if (id === ENTER_ID) {
                setEnterId(true);
                onChange({ ...node, id: "" });
                return;
              }
              onChange(
                { ...node, id },
                options.find((option) => option.id === id)?.name
              );
            }}
            required
          >
            <option value="" disabled>
              {isLoading
                ? "Loading…"
                : options.length === 0
                  ? "None found"
                  : "Select one"}
            </option>
            {options.map((option) => (
              <option key={option.id} value={option.id}>
                {option.name}
              </option>
            ))}
            <option value={ENTER_ID}>Enter an ID…</option>
          </NativeSelect>
        </Field>
      )}
    </>
  );
}
