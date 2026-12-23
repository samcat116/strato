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
}

export function DialogSubmitFooter({
  submitLabel,
  pendingLabel,
  isPending,
  disabled = false,
  destructive = false,
  onCancel,
}: DialogSubmitFooterProps) {
  return (
    <DialogFooter>
      <Button
        type="button"
        variant="outline"
        onClick={onCancel}
        className="border-input text-foreground/80 hover:bg-accent"
        disabled={isPending}
      >
        Cancel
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
