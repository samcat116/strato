"use client";

import { createContext, useContext, useState, type ReactNode } from "react";
import { createPortal } from "react-dom";

import { PageHeader, PageShell } from "@/components/ui/page-header";
import { NoOrganizationSelected, PageLoading } from "@/components/ui/page-states";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { useCurrentOrgAccess } from "@/lib/hooks/use-current-org-access";

const PageActionsSlot = createContext<HTMLElement | null>(null);

/**
 * Puts a section's create button in the header of the `OrgAccessPage` around
 * it, so the section keeps the button's state and permission check.
 */
export function PageActions({ children }: { children: ReactNode }) {
  const slot = useContext(PageActionsSlot);
  return slot && createPortal(children, slot);
}

/**
 * A page about the current organization. Resolves the organization and whether
 * the viewer can manage it, then hands both to `children`, which can add to the
 * page header with `PageActions`.
 */
export function OrgAccessPage({
  title,
  description,
  children,
}: {
  title: string;
  description: ReactNode;
  children: (access: { orgId: string; canManage: boolean }) => ReactNode;
}) {
  const { orgId, canManage, isLoading, error, retry } = useCurrentOrgAccess();
  const [actionsSlot, setActionsSlot] = useState<HTMLElement | null>(null);

  if (isLoading) return <PageLoading />;
  if (!orgId && !error) return <NoOrganizationSelected />;

  return (
    <PageShell>
      <PageHeader
        title={title}
        description={description}
        actions={<div ref={setActionsSlot} className="contents" />}
      />
      <QueryErrorNotice
        resource="organization access"
        error={error}
        hasData={!!orgId}
        onRetry={() => void retry()}
      />
      <PageActionsSlot.Provider value={actionsSlot}>
        {orgId && children({ orgId, canManage })}
      </PageActionsSlot.Provider>
    </PageShell>
  );
}
