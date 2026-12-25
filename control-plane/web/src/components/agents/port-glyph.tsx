import type { HostNetworkPort } from "@/types/api";
import { isPortInUse } from "./host-model";

const METAL = "fill-muted stroke-muted-foreground/60";
const CAVITY = "fill-background stroke-muted-foreground/60";
const PLUG = "fill-foreground/80";

/**
 * The port as it looks on the back of the host: a cage for a transceiver, a
 * jack for a twisted pair cable, or a plain opening when the driver doesn't say
 * which. The text next to it carries the same facts.
 */
export function PortGlyph({
  port,
  className,
}: {
  port: HostNetworkPort;
  className?: string;
}) {
  const light = port.linkUp
    ? "fill-success"
    : isPortInUse(port)
      ? "fill-warning"
      : "fill-muted-foreground/30";

  if (port.connector === "fibre" || port.connector === "direct_attach") {
    return (
      <svg aria-hidden="true" viewBox="0 0 80 44" className={className}>
        <rect x="1" y="10" width="78" height="33" rx="4" className="fill-background" />
        <rect x="1" y="10" width="78" height="33" rx="4" className={METAL} />
        <rect x="7" y="16" width="66" height="21" rx="2" className={CAVITY} />
        {port.linkUp && (
          <>
            <rect x="10" y="18" width="60" height="17" rx="1.5" className={PLUG} />
            <circle cx="29" cy="26.5" r="5" className="fill-background" />
            <circle cx="51" cy="26.5" r="5" className="fill-background" />
          </>
        )}
        <rect x="4" y="2" width="10" height="5" rx="1" className={light} />
      </svg>
    );
  }

  return (
    <svg aria-hidden="true" viewBox="0 0 56 44" className={className}>
      <rect x="1" y="1" width="54" height="42" rx="5" className="fill-background" />
      <rect x="1" y="1" width="54" height="42" rx="5" className={METAL} />
      {port.connector === "twisted_pair" ? (
        <path d="M12 11H44V30H38V35H33V38H23V35H18V30H12Z" className={CAVITY} />
      ) : (
        <rect x="12" y="13" width="32" height="22" rx="2" className={CAVITY} />
      )}
      {port.linkUp && (
        <path
          d={
            port.connector === "twisted_pair"
              ? "M16 15H40V29H32V36H24V29H16Z"
              : "M16 17H40V31H16Z"
          }
          className={PLUG}
        />
      )}
      <rect x="4" y="4" width="8" height="4" rx="1" className={light} />
      <rect x="44" y="4" width="8" height="4" rx="1" className={light} />
    </svg>
  );
}
