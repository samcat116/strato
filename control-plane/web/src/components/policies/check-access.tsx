"use client";

import Link from "next/link";
import { useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { CircleCheck, CircleX, UserRoundSearch } from "lucide-react";

import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
  DialogTrigger,
} from "@/components/ui/dialog";
import { Skeleton } from "@/components/ui/skeleton";
import { accessPoliciesApi } from "@/lib/api/access-policies";
import { authorizationApi } from "@/lib/api/authorization";
import { errorMessage } from "@/lib/errors";
import { useActionCatalog } from "@/lib/hooks";
import { useOrganization } from "@/providers";
import type { AccessExplanation, AccessPolicyNameType, IAMNodeType } from "@/types/api";
import { OptionPicker } from "./option-picker";
import {
  permissionLabel,
  serviceLabel,
  typeLabel,
  typeName,
  type Principal,
} from "./policy-model";
import { Chip, FieldGroup } from "./policy-parts";
import { useNameOptions } from "./use-policy-options";

/** Asks what one person or machine may do at a place, and names the policies behind the answer. */
export function CheckAccess({ type, id }: { type: IAMNodeType; id: string }) {
  return (
    <Dialog>
      <DialogTrigger asChild>
        <Button size="sm" variant="outline">
          <UserRoundSearch /> Check Access
        </Button>
      </DialogTrigger>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>Check someone&apos;s access</DialogTitle>
          <DialogDescription>
            Pick a person or machine and a permission to see whether this {typeName(type)} lets
            them, and why.
          </DialogDescription>
        </DialogHeader>
        <CheckFields type={type} id={id} />
      </DialogContent>
    </Dialog>
  );
}

function CheckFields({ type, id }: { type: IAMNodeType; id: string }) {
  const { currentOrg } = useOrganization();
  // An organization's own page can show another one than the current.
  const organizationId = type === "organization" ? id : (currentOrg?.id ?? "");
  // A group never makes a request, only its members do. The same goes for a label.
  const people = useNameOptions(organizationId).principals.filter(
    ({ item }) => item.type !== "group" && item.type !== "label"
  );
  const { data: catalog = [] } = useActionCatalog();
  const permissions = catalog.flatMap(({ service, actions }) =>
    actions
      .filter(({ resourceTypes }) => resourceTypes.includes(type))
      .map(({ action }) => ({
        key: action,
        label: permissionLabel(action),
        detail: action,
        group: serviceLabel(service),
      }))
  );
  const [who, setWho] = useState<Principal | null>(null);
  const [permission, setPermission] = useState<string | null>(null);
  const [problem, setProblem] = useState<string | null>(null);

  const find = async (text: string) => {
    setProblem(null);
    try {
      const found = await accessPoliciesApi.lookUp(organizationId, {
        who: [text.includes("/") ? text : `user/${text}`],
      });
      if (found.who[0].type === "label") throw new Error("A label asks for nothing. Pick someone who carries it.");
      setWho(found.who[0] as Principal);
    } catch (failure) {
      setProblem(errorMessage(failure, "The name couldn't be looked up"));
    }
  };

  const label =
    who &&
    (people.find(({ item }) => item.type === who.type && item.id === who.id)?.label ??
      who.name ??
      who.id);

  return (
    <div className="space-y-4">
      <FieldGroup label="Who">
        {who && label ? (
          <ul>
            <Chip label={label} detail={typeLabel(who.type)} onRemove={() => setWho(null)} />
          </ul>
        ) : (
          <OptionPicker
            id="check-who"
            label="Whose access to check"
            placeholder="A person or machine…"
            options={people}
            onPick={(key) => {
              setProblem(null);
              setWho(people.find((option) => option.key === key)?.item ?? null);
            }}
            textHint="Find"
            onEnterText={(text) => void find(text)}
          />
        )}
        {problem && (
          <p role="alert" className="text-xs text-destructive">
            {problem}
          </p>
        )}
      </FieldGroup>
      <FieldGroup label="Permission">
        {permission ? (
          <ul>
            <Chip
              label={permissionLabel(permission)}
              detail={permission}
              onRemove={() => setPermission(null)}
            />
          </ul>
        ) : (
          <OptionPicker
            id="check-permission"
            label="Permission to check"
            placeholder="A permission…"
            options={permissions}
            onPick={setPermission}
          />
        )}
      </FieldGroup>
      {who && label && permission && (
        <Answer who={who} label={label} permission={permission} node={{ type, id }} />
      )}
    </div>
  );
}

function Answer({
  who,
  label,
  permission,
  node,
}: {
  who: Principal;
  label: string;
  permission: string;
  node: { type: IAMNodeType; id: string };
}) {
  const query = useQuery({
    queryKey: ["access-check", who.type, who.id, permission, node.type, node.id],
    queryFn: ({ signal }) =>
      authorizationApi.explain(
        { key: "answer", action: permission, node },
        { type: who.type as AccessPolicyNameType, id: who.id },
        signal
      ),
    // Policies change, and somebody is waiting for what holds now.
    staleTime: 0,
    gcTime: 0,
  });
  if (query.error) {
    return (
      <p role="alert" className="text-sm text-destructive">
        {errorMessage(query.error, "The access couldn't be checked")}
      </p>
    );
  }
  if (!query.data) return <Skeleton className="h-16 w-full bg-muted" />;

  const { allowed, explanation } = query.data;
  const Icon = allowed ? CircleCheck : CircleX;
  return (
    <div role="status" className="space-y-2 rounded-md border p-3 text-sm">
      <p className="flex items-center gap-2 font-medium">
        <Icon
          aria-hidden="true"
          className={allowed ? "size-4 text-success" : "size-4 text-destructive"}
        />
        {allowed ? "Yes, allowed" : "No, not allowed"}
      </p>
      {explanation && <p>{reason(explanation, allowed, label)}</p>}
      {!!explanation?.policies.length && (
        <ul className="space-y-1">
          {explanation.policies.map(({ kind, id, name }) => (
            <li key={id}>
              {kind === "policy" ? (
                <Link href={`/access/policies/${id}`} className="font-medium hover:underline">
                  {name}
                </Link>
              ) : (
                <>
                  <span className="font-medium">{name}</span>{" "}
                  <span className="text-xs text-muted-foreground">
                    {kind === "guardrail" ? "Guardrail" : "Custom policy"}
                  </span>
                </>
              )}
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}

function reason({ cause, policies }: AccessExplanation, allowed: boolean, name: string): string {
  const plural = policies.length > 1;
  switch (cause) {
    case "policy":
      return plural ? "These policies allow it:" : "This policy allows it:";
    case "blocked":
      return plural ? "These block it, whatever else allows it:" : "This blocks it, whatever else allows it:";
    case "membership":
      return "Everyone in the organization may do this.";
    case "system_administrator":
      return allowed ? `${name} is a system administrator.` : "Only a system administrator may do this.";
    case "inactive":
      return `${name} can't use Strato: the account is disabled, or it has no identity.`;
    default:
      return "No policy gives this permission here.";
  }
}
