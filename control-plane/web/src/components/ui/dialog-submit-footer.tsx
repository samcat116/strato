import type { ReactNode } from "react";
import { Loader2 } from "lucide-react";

import { Button } from "@/components/ui/button";
import { DialogFooter } from "@/components/ui/dialog";

interface DialogSubmitFooterProps {
  submitLabel: string;
  pendingLabel: string;
  isPending: boolean;
  disabled?: boolean;
  destructive?: boolean;
  onCancel: () => void;
  /** "Close" suits a dialog that stays open after it saves. */
  cancelLabel?: string;
  /** Another action on what the dialog shows, such as removing it. */
  leading?: ReactNode;
}

export function DialogSubmitFooter({
  submitLabel,
  pendingLabel,
  isPending,
  disabled = false,
  destructive = false,
  onCancel,
  cancelLabel = "Cancel",
  leading,
}: DialogSubmitFooterProps) {
  return (
    <DialogFooter>
      {leading && <div className="flex sm:mr-auto">{leading}</div>}
      <Button
        type="button"
        variant="outline"
        onClick={onCancel}
        className="border-input text-foreground/80 hover:bg-accent"
        disabled={isPending}
      >
        {cancelLabel}
      </Button>
      <Button
        type="submit"
        variant={destructive ? "destructive" : "default"}
        disabled={isPending || disabled}
      >
        {isPending ? (
          <>
            <Loader2 className="h-4 w-4 animate-spin" />
            {pendingLabel}
          </>
        ) : (
          submitLabel
        )}
      </Button>
    </DialogFooter>
  );
}
