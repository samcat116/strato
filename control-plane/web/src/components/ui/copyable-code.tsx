import type { ReactNode } from "react";

import { CopyButton } from "@/components/ui/copy-button";
import { WithInfo } from "@/components/ui/info-tip";
import { cn } from "@/lib/utils";

/**
 * Monospace text on a background that stays dark in both themes, for secrets,
 * commands, and payloads. The `dark` class gives the text inside the dark
 * theme's colors whichever theme the page is in.
 */
export function CodeBlock({
  wrap = false,
  className,
  children,
}: {
  /** Break long lines instead of scrolling sideways. */
  wrap?: boolean;
  className?: string;
  children: ReactNode;
}) {
  return (
    <pre
      className={cn(
        "dark min-w-0 rounded bg-terminal p-2 font-mono text-sm text-success",
        wrap ? "whitespace-pre-wrap break-all" : "overflow-x-auto whitespace-pre",
        className
      )}
    >
      {children}
    </pre>
  );
}

/** A labelled secret, command, or address with a button that copies it. */
export function CopyableCode({
  label,
  value,
  copyLabel,
  toastMessage,
  wrap,
  hint,
  info,
}: {
  label: ReactNode;
  value: string;
  /** Names the copy button, such as "Copy API key". */
  copyLabel: string;
  toastMessage: string;
  wrap?: boolean;
  /** What to do with the value, or something people must not miss. */
  hint?: ReactNode;
  /** A longer explanation, behind an info icon beside the label. */
  info?: ReactNode;
}) {
  return (
    <div className="min-w-0 space-y-2 rounded-lg border border-border bg-background p-4">
      <WithInfo label={label} info={info}>
        <p className="text-sm font-medium text-muted-foreground">{label}</p>
      </WithInfo>
      <div className={cn("flex gap-2", wrap ? "items-start" : "items-center")}>
        <CodeBlock wrap={wrap} className="flex-1">
          {value}
        </CodeBlock>
        <CopyButton
          value={value}
          label={copyLabel}
          toastMessage={toastMessage}
          variant="outline"
          size="sm"
        />
      </div>
      {hint != null && <p className="text-sm text-muted-foreground">{hint}</p>}
    </div>
  );
}
