import { Badge } from "@/components/ui/badge";
const config: Record<string, { label: string; className: string }> = {
  x509: {
    label: "x509",
    className: "bg-info/15 text-info border-info/25",
  },
  jwt: {
    label: "jwt",
    className: "bg-highlight/15 text-highlight border-highlight/25",
  },
};

/** A small monospace badge for an SVID kind (x509 / jwt). */
export function SVIDBadge({ type }: { type: string }) {
  const { label, className } = config[type] ?? {
    label: type,
    className: "bg-muted text-muted-foreground border-border",
  };
  return (
    <Badge
      variant="outline"
      className={`font-mono text-[10px] leading-none px-1.5 py-0.5 ${className}`}
    >
      {label}
    </Badge>
  );
}
