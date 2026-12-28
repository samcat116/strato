import type { ReactNode } from "react";

import { cn } from "@/lib/utils";
import { WithInfo } from "@/components/ui/info-tip";

/** A titled part of a page, set apart by space instead of a box. */
export function PageSection({
  title,
  info,
  actions,
  className,
  children,
}: {
  title: ReactNode;
  /** What the section is for, behind an info icon beside the title. */
  info?: ReactNode;
  actions?: ReactNode;
  className?: string;
  children: ReactNode;
}) {
  return (
    <section className={cn("min-w-0", className)}>
      <div className="mb-3 flex min-h-8 items-center justify-between gap-3">
        <WithInfo label={title} info={info}>
          <h2 className="flex items-center gap-2 text-lg font-semibold text-foreground">
            {title}
          </h2>
        </WithInfo>
        {actions}
      </div>
      {children}
    </section>
  );
}

/** Facts as rows between thin lines. */
export function DetailRows({ children }: { children: ReactNode }) {
  return <dl className="border-t border-border text-sm">{children}</dl>;
}

/** One fact. Renders nothing without a value. */
export function DetailRow({
  label,
  children,
}: {
  label: string;
  children: ReactNode;
}) {
  if (children == null || children === false || children === "") return null;
  return (
    <div className="grid grid-cols-[8.5rem_minmax(0,1fr)] gap-3 border-b border-border py-2">
      <dt className="text-muted-foreground">{label}</dt>
      <dd className="break-words text-foreground">{children}</dd>
    </div>
  );
}
