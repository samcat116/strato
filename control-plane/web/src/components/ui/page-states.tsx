import type { ReactNode } from "react";
import { ShieldAlert } from "lucide-react";

import { PageShell } from "@/components/ui/page-header";
import { Skeleton } from "@/components/ui/skeleton";

/** Placeholder while a page is still working out who the viewer is. */
export function PageLoading() {
  return (
    <PageShell>
      <Skeleton className="h-8 w-64 bg-muted" />
      <Skeleton className="h-64 w-full bg-muted" />
    </PageShell>
  );
}

/** A page that cannot show anything in the current context, and why. */
export function PageMessage({
  icon,
  children,
}: {
  icon?: ReactNode;
  children: ReactNode;
}) {
  return (
    <PageShell className="py-12 text-center">
      {icon}
      <p className="text-muted-foreground">{children}</p>
    </PageShell>
  );
}

export function NoOrganizationSelected() {
  return <PageMessage>No organization selected</PageMessage>;
}

/** `task` completes "You need system administrator rights to …". */
export function SystemAdminRequired({ task }: { task: string }) {
  return (
    <PageMessage
      icon={
        <ShieldAlert className="mx-auto h-10 w-10 text-muted-foreground" />
      }
    >
      You need system administrator rights to {task}.
    </PageMessage>
  );
}
