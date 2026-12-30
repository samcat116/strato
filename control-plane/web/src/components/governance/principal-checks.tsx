"use client";

import { useState, useRef } from "react";
import { useMutation } from "@tanstack/react-query";
import { Button } from "@/components/ui/button";
import { Card, CardHeader, CardTitle, CardContent } from "@/components/ui/card";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { authorizationApi } from "@/lib/api/authorization";
import { errorMessage } from "@/lib/errors";
import { useActionCatalog, useGroups, usePeople } from "@/lib/hooks";
import { useServiceAccounts } from "@/lib/hooks/use-project-integrations";
import { useWorkloadRegistrations } from "@/lib/hooks/use-workload-registrations";
import { useAuth, useOrganization, useProjectContext } from "@/providers";
import type { ActionCheckItem } from "@/types/api";
import { NodePicker } from "./node-picker";

type PickedPrincipal = {
  type: "user" | "group" | "service_account" | "workload";
  id: string;
};

function emptyCheck(key: string): ActionCheckItem {
  return { key, action: "", node: { type: "project", id: "" } };
}

export function PrincipalChecks() {
  const { currentOrg } = useOrganization();
  const { currentProject } = useProjectContext();
  return (
    <Card>
      <CardHeader>
        <CardTitle
          className="text-lg font-semibold"
          info="Check up to 50 actions for one principal. You need permission to read policy on each resource. Group results reflect bindings. Individual members may have different access."
        >
          Check Permissions
        </CardTitle>
      </CardHeader>
      <CardContent>
        <CheckForm
          key={currentOrg?.id + "-" + currentProject?.id}
          orgId={currentOrg?.id ?? ""}
          projectId={currentProject?.id ?? ""}
        />
      </CardContent>
    </Card>
  );
}

function CheckForm({ orgId, projectId }: { orgId: string; projectId: string }) {
  const { user } = useAuth();
  const catalog = useActionCatalog();
  const { data: users = [] } = usePeople(orgId);
  const { data: groups = [] } = useGroups(orgId);
  const { data: accounts = [] } = useServiceAccounts(projectId);
  const { data: workloads = [] } = useWorkloadRegistrations(!!user?.isSystemAdmin);
  const [principal, setPrincipal] = useState<PickedPrincipal>({ type: "user", id: "" });
  const [checks, setChecks] = useState([emptyCheck("0")]);
  const next = useRef(1);
  const lookup = useMutation({
    mutationFn: () => authorizationApi.check(checks, undefined, principal),
  });
  function change(rows: ActionCheckItem[]) {
    lookup.reset();
    setChecks(rows);
  }
  function update(row: ActionCheckItem) {
    change(checks.map((item) => (item.key === row.key ? row : item)));
  }
  const options = {
    user: users.map((user) => ({ id: user.id, name: user.displayName || user.username })),
    group: groups,
    service_account: accounts,
    workload: workloads
      .filter((entry) => entry.kind === "workload")
      .map((entry) => ({ id: entry.id, name: entry.spiffeId })),
  }[principal.type];
  return (
    <form
      onSubmit={(event) => {
        event.preventDefault();
        if (!lookup.isPending) lookup.mutate();
      }}
    >
      <fieldset className="space-y-4" disabled={lookup.isPending}>
        <div className="grid gap-3 sm:grid-cols-[12rem_1fr]">
          <Field id="principal-type" label="Principal type">
            <NativeSelect
              id="principal-type"
              value={principal.type}
              onChange={(e) => {
                lookup.reset();
                setPrincipal({ type: e.target.value as PickedPrincipal["type"], id: "" });
              }}
            >
              <option value="user">User</option>
              <option value="group">Group</option>
              <option value="service_account">Service account</option>
              <option value="workload">Workload</option>
            </NativeSelect>
          </Field>
          <Field id="principal-id" label="Principal ID">
            <Input
              id="principal-id"
              required
              list="principal-choices"
              value={principal.id}
              placeholder="Choose a principal or enter a UUID"
              onChange={(e) => {
                lookup.reset();
                setPrincipal({ ...principal, id: e.target.value.trim() });
              }}
            />
            <datalist id="principal-choices">
              {options.map((p) => (
                <option key={p.id} value={p.id}>
                  {p.name}
                </option>
              ))}
            </datalist>
          </Field>
        </div>
        <datalist id="check-actions">
          {catalog.data?.flatMap((group) =>
            group.actions.map((item) => <option key={item.action} value={item.action} />)
          )}
        </datalist>
        {checks.map((row) => (
          <div
            key={row.key}
            className="grid items-end gap-3 border-t pt-3 md:grid-cols-[1fr_1fr_1fr_auto]"
          >
            <Field id={"action-" + row.key} label="Action">
              <Input
                id={"action-" + row.key}
                required
                list="check-actions"
                placeholder="project:read"
                value={row.action}
                onChange={(e) => update({ ...row, action: e.target.value.trim() })}
              />
            </Field>
            <NodePicker
              prefix={"check-" + row.key}
              node={row.node}
              onChange={(node) => update({ ...row, node })}
            />
            <div className="flex items-center gap-2">
              {lookup.data && (
                <strong role="status" className="text-sm">
                  {lookup.data.results[row.key] === true
                    ? "Allowed"
                    : lookup.data.results[row.key] === false
                      ? "Denied"
                      : "Unknown"}
                </strong>
              )}
              {checks.length > 1 && (
                <Button
                  type="button"
                  size="sm"
                  variant="outline"
                  onClick={() => change(checks.filter((item) => item.key !== row.key))}
                >
                  Remove
                </Button>
              )}
            </div>
          </div>
        ))}
        <div className="flex gap-2">
          <Button
            type="button"
            variant="outline"
            disabled={checks.length >= 50}
            onClick={() => change([...checks, emptyCheck(String(next.current++))])}
          >
            Add check
          </Button>
          <Button
            type="submit"
            disabled={!principal.id || checks.some((row) => !row.action || !row.node.id)}
          >
            Check permissions
          </Button>
        </div>
        {lookup.error && (
          <p className="text-sm text-destructive" role="alert">
            {errorMessage(lookup.error, "Permission check failed")}
          </p>
        )}
      </fieldset>
    </form>
  );
}
