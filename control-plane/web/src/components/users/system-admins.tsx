"use client";

import Link from "next/link";
import { Plus } from "lucide-react";

import { INSTALLATION } from "@/components/policies/policy-model";
import { PolicyTable } from "@/components/policies/policy-table";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { useAccessPolicies } from "@/lib/hooks";

const where = `${INSTALLATION.type}/${INSTALLATION.id}`;

/** Where a system admin is added, for someone in particular if there is an ID. */
export const newSystemAdminHref = (userId?: string) =>
  `/access/policies/new?where=${where}${userId ? `&who=user/${userId}` : ""}`;

/** The policies that make people system admins. */
export function SystemAdmins() {
  const query = useAccessPolicies({ where });
  return (
    <Card>
      <CardHeader className="flex flex-row items-center justify-between">
        <CardTitle
          className="text-lg"
          info="Each policy names people who can do everything on this installation. One of them must stay without an end date."
        >
          System Admins
        </CardTitle>
        <Button asChild size="sm">
          <Link href={newSystemAdminHref()}>
            <Plus /> Add System Admin
          </Link>
        </Button>
      </CardHeader>
      <CardContent>
        <QueryErrorNotice
          resource="system admins"
          error={query.error}
          hasData={query.data !== undefined}
          onRetry={() => void query.refetch()}
        />
        <PolicyTable
          policies={query.data ?? []}
          isLoading={query.isLoading}
          emptyMessage="No policy makes anyone system admin."
        />
      </CardContent>
    </Card>
  );
}
