import type { components } from "@/types/openapi";

type CarriedLabel = components["schemas"]["CarriedLabel"];

/** The labels that somebody or something has through its groups, and from which. */
export function CarriedLabels({ labels }: { labels: CarriedLabel[] }) {
  if (labels.length === 0) return <span className="text-muted-foreground">—</span>;
  return (
    <ul className="space-y-1">
      {labels.map(({ key, value, groups }) => (
        <li key={`${key}=${value}`} className="flex flex-wrap items-baseline gap-x-2">
          <span className="font-mono text-xs break-all text-foreground">
            {value ? `${key}=${value}` : key}
          </span>
          <span className="text-xs text-muted-foreground">
            from {groups.map(({ name }) => name).join(", ")}
          </span>
        </li>
      ))}
    </ul>
  );
}
