"use client";

import { isValidElement, useRef, useState, type ReactNode } from "react";
import * as TooltipPrimitive from "@radix-ui/react-tooltip";
import { Info } from "lucide-react";

import { cn } from "@/lib/utils";

/**
 * An "i" in a circle that shows an explanation on hover, on keyboard focus, and
 * on tap. Only for text that people can do without: errors, warnings, and what
 * state something is in stay on the page.
 */
export function InfoTip({
  label,
  className,
  children,
}: {
  /** What the text explains, for screen readers: "About {label}". */
  label: string;
  className?: string;
  children: ReactNode;
}) {
  const [open, setOpen] = useState(false);
  const trigger = useRef<HTMLButtonElement>(null);

  return (
    <TooltipPrimitive.Provider delayDuration={100}>
      <TooltipPrimitive.Root open={open} onOpenChange={setOpen}>
        <TooltipPrimitive.Trigger
          ref={trigger}
          type="button"
          data-slot="info-tip"
          aria-label={`About ${label}`}
          // Radix closes a tooltip when its trigger is pressed, which would
          // leave touch screens, where nothing hovers, without a way to open it.
          onPointerDown={(event) => event.preventDefault()}
          onClick={(event) => {
            event.preventDefault();
            setOpen(true);
          }}
          className={cn(
            "relative inline-flex size-3.5 shrink-0 cursor-help items-center justify-center rounded-full text-muted-foreground transition-colors outline-none",
            "hover:text-foreground focus-visible:text-foreground focus-visible:ring-2 focus-visible:ring-ring",
            // A larger target than the icon, for fingers.
            "after:absolute after:-inset-1.5",
            className
          )}
        >
          <Info aria-hidden="true" className="size-3.5" />
        </TooltipPrimitive.Trigger>
        <TooltipPrimitive.Portal>
          <TooltipPrimitive.Content
            sideOffset={6}
            collisionPadding={8}
            onPointerDownOutside={(event) => {
              if (trigger.current?.contains(event.target as Node)) {
                event.preventDefault();
              }
            }}
            className="z-50 max-w-xs rounded-md border bg-popover px-3 py-2 text-left text-xs leading-relaxed font-normal text-pretty break-words text-popover-foreground shadow-md animate-in fade-in-0 data-[state=closed]:animate-out data-[state=closed]:fade-out-0"
          >
            {children}
          </TooltipPrimitive.Content>
        </TooltipPrimitive.Portal>
      </TooltipPrimitive.Root>
    </TooltipPrimitive.Provider>
  );
}

/** The words in a label, which may be split over several elements. */
function textOf(node: ReactNode): string {
  if (typeof node === "string" || typeof node === "number") return String(node);
  if (Array.isArray(node)) return node.map(textOf).join("");
  if (isValidElement<{ children?: ReactNode }>(node)) {
    return textOf(node.props.children);
  }
  return "";
}

/** Puts an `InfoTip` beside a label or heading when there is one to show. */
export function WithInfo({
  label,
  info,
  className,
  children,
}: {
  /** What the text explains; its words name the icon for screen readers. */
  label: ReactNode;
  info?: ReactNode;
  className?: string;
  children: ReactNode;
}) {
  if (info == null) return children;
  return (
    <div className={cn("flex items-center gap-1.5", className)}>
      {children}
      <InfoTip label={textOf(label)}>{info}</InfoTip>
    </div>
  );
}
