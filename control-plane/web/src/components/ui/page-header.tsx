import type { PropsWithChildren, ReactNode } from "react";

import { WithInfo } from "@/components/ui/info-tip";
import { cn } from "@/lib/utils";

/** Width and vertical rhythm shared by every top-level dashboard page. */
export function PageShell({
  className,
  children,
}: PropsWithChildren<{ className?: string }>) {
  return (
    <div className={cn("mx-auto max-w-7xl space-y-6", className)}>
      {children}
    </div>
  );
}

/**
 * The heading of a top-level page. `title` matches the page's sidebar label so
 * the two never disagree about what a page is called; `actions` holds the
 * page's create button and anything else that acts on the whole page.
 */
export function PageHeader({
  title,
  description,
  info,
  actions,
}: {
  title: string;
  /** What the page shows right now, in a few words. */
  description?: ReactNode;
  /** What the page is for, behind an info icon beside the title. */
  info?: ReactNode;
  actions?: ReactNode;
}) {
  return (
    <div className="flex flex-col gap-4 sm:flex-row sm:items-center sm:justify-between">
      <div className="min-w-0">
        <WithInfo label={title} info={info}>
          <h1 className="text-2xl font-semibold text-foreground">{title}</h1>
        </WithInfo>
        {description != null && (
          <p className="text-muted-foreground">{description}</p>
        )}
      </div>
      {actions != null && (
        <div className="flex shrink-0 flex-wrap items-center gap-2">
          {actions}
        </div>
      )}
    </div>
  );
}
