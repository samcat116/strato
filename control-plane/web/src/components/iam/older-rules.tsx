"use client";

import Link from "next/link";

import { usePolicies, useRoles } from "@/lib/hooks";

const link = "text-foreground underline underline-offset-4";

/** Said above rules that policies replace. No new ones can be added. */
export function ReplacedByPolicies({ what }: { what: string }) {
  return (
    <p className="mb-4 text-sm text-muted-foreground">
      {what} keep working and can still be changed. New ones are{" "}
      <Link href="/access/policies" className={link}>
        policies
      </Link>
      .
    </p>
  );
}

/** Points to an organization's rules that aren't policies yet, if it has any. */
export function OlderRules({ organizationId }: { organizationId: string }) {
  const roles = useRoles("organization", organizationId).data?.filter((role) => !role.managed) ?? [];
  const custom = usePolicies("organization", organizationId).data ?? [];
  const found = [
    { count: roles.length, one: "custom role", many: "custom roles", href: "/access/roles" },
    {
      count: custom.length,
      one: "custom Cedar policy",
      many: "custom Cedar policies",
      href: "/access/custom-policies",
    },
  ].filter(({ count }) => count > 0);
  if (found.length === 0) return null;

  return (
    <p className="mb-4 text-sm text-muted-foreground">
      Not in this list, but still in effect:{" "}
      {found.map(({ count, one, many, href }, index) => (
        <span key={href}>
          {index > 0 && " and "}
          <Link href={href} className={link}>
            {count} {count === 1 ? one : many}
          </Link>
        </span>
      ))}
      .
    </p>
  );
}
