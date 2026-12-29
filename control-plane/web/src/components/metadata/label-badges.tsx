import { Badge } from "@/components/ui/badge";
import { sortedEntries } from "@/lib/metadata";

/** How many labels a table row shows; the last badge names the rest. */
const SHOWN = 3;

/** A resource's labels under its name in a table. */
export function LabelBadges({ labels }: { labels: Record<string, string> | undefined }) {
  const entries = sortedEntries(labels);
  if (entries.length === 0) return null;
  const text = ([key, value]: [string, string]) => (value ? `${key}=${value}` : key);
  const rest = entries.slice(SHOWN);
  return (
    <div className="mt-1 flex max-w-xs flex-wrap gap-1">
      {entries.slice(0, SHOWN).map((entry) => (
        <Badge
          key={entry[0]}
          variant="outline"
          title={text(entry)}
          className="max-w-48 justify-start font-mono font-normal text-muted-foreground"
        >
          <span className="truncate">{text(entry)}</span>
        </Badge>
      ))}
      {rest.length > 0 && (
        <Badge
          variant="outline"
          title={rest.map(text).join("\n")}
          className="font-normal text-muted-foreground"
        >
          +{rest.length}
        </Badge>
      )}
    </div>
  );
}
