"use client";

import { useEffect, useRef } from "react";

import { cn } from "@/lib/utils";
import type { HostNetworkPort } from "@/types/api";
import { isPortInUse, portLink, portRole } from "./host-model";
import { PortGlyph } from "./port-glyph";

function PortButton({
  port,
  picked,
  onPick,
}: {
  port: HostNetworkPort;
  picked: boolean;
  onPick: () => void;
}) {
  const isDown = !port.linkUp && isPortInUse(port);
  return (
    <button
      type="button"
      aria-label={[port.name, portRole(port), portLink(port)]
        .filter(Boolean)
        .join(", ")}
      aria-pressed={picked}
      onClick={onPick}
      className="flex w-full flex-col items-center rounded-md px-1 text-center text-xs outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset"
    >
      <span className="flex h-10 items-end pb-1.5 text-foreground">
        {portRole(port)}
      </span>
      <PortGlyph port={port} className="h-11" />
      <span
        aria-hidden="true"
        className={cn(
          "h-8 border-l-2",
          port.linkUp
            ? picked
              ? "border-l-4 border-info"
              : "border-muted-foreground/60"
            : isDown
              ? "border-dashed border-warning"
              : "border-transparent"
        )}
      />
      <span
        className={cn(
          "mt-1 border-b-2 pb-0.5 font-mono text-[11px] break-all @2xl:text-xs",
          picked ? "border-info text-info" : "border-transparent text-foreground"
        )}
      >
        {port.name}
      </span>
      <span
        className={cn(
          "mt-1 font-medium",
          port.linkUp
            ? "text-success"
            : isDown
              ? "text-warning"
              : "text-muted-foreground"
        )}
      >
        {portLink(port)}
      </span>
    </button>
  );
}

/**
 * The ports on the bottom edge of the host's outline. The outline's last part
 * is drawn here, so that the edge runs behind the ports; a host with more ports
 * than fit scrolls them along it.
 */
export function HostPorts({
  ports,
  pickedName,
  onPick,
}: {
  ports: HostNetworkPort[];
  pickedName: string | undefined;
  onPick: (name: string) => void;
}) {
  const listRef = useRef<HTMLUListElement>(null);

  // Start at the port that is described below the drawing.
  useEffect(() => {
    const list = listRef.current;
    const picked = list?.querySelector('[aria-pressed="true"]')?.parentElement;
    if (!list || !picked) return;
    list.scrollLeft =
      picked.offsetLeft - (list.clientWidth - picked.offsetWidth) / 2;
  }, []);

  return (
    <div className="relative">
      <div
        aria-hidden="true"
        className="absolute inset-x-0 top-0 h-[62px] rounded-b-md border-2 border-t-0 border-foreground"
      />
      <ul
        ref={listRef}
        aria-label="Network ports"
        className="relative mx-3 flex overflow-x-auto"
      >
        {ports.map((port) => (
          <li
            key={port.name}
            className={cn(
              "flex-1 @2xl:min-w-28",
              // Cuts the last visible port in half when there are more.
              ports.length > 4 ? "min-w-24" : "min-w-20"
            )}
          >
            <PortButton
              port={port}
              picked={port.name === pickedName}
              onPick={() => onPick(port.name)}
            />
          </li>
        ))}
      </ul>
    </div>
  );
}
