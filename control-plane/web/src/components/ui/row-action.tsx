import type { LucideIcon } from "lucide-react";
import { Loader2 } from "lucide-react";

import { Button } from "@/components/ui/button";
import { cn } from "@/lib/utils";

/**
 * One icon button in a table's Actions column. `label` names the action and its
 * target for assistive technology; `title` is the tooltip, and says why when
 * the action is disabled.
 */
export function RowAction({
  icon: Icon,
  label,
  title,
  onClick,
  destructive = false,
  disabled = false,
  busy = false,
}: {
  icon: LucideIcon;
  label: string;
  title: string;
  onClick: () => void;
  destructive?: boolean;
  disabled?: boolean;
  busy?: boolean;
}) {
  return (
    <Button
      type="button"
      size="sm"
      variant="ghost"
      className={cn(
        destructive
          ? "text-destructive hover:bg-destructive/10 hover:text-destructive"
          : "text-foreground/80"
      )}
      aria-label={label}
      title={title}
      disabled={disabled || busy}
      onClick={onClick}
    >
      {busy ? <Loader2 className="animate-spin" /> : <Icon />}
    </Button>
  );
}
