import { cn } from "@/lib/utils";

/** The colored dot and label in the corner of a console. */
export function ConnectionStatus({
  isConnected,
  isConnecting,
  disconnectedLabel = "Disconnected",
}: {
  isConnected: boolean;
  isConnecting: boolean;
  disconnectedLabel?: string;
}) {
  return (
    <div className="flex items-center gap-2">
      <div
        className={cn(
          "h-2 w-2 rounded-full",
          isConnected
            ? "bg-success"
            : isConnecting
              ? "animate-pulse bg-warning"
              : "bg-destructive"
        )}
      />
      <span className="text-xs text-muted-foreground">
        {isConnected
          ? "Connected"
          : isConnecting
            ? "Connecting..."
            : disconnectedLabel}
      </span>
    </div>
  );
}
