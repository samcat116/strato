"use client";

import { ArrowUpRight, CircleArrowUp } from "lucide-react";
import { useRelease } from "@/lib/hooks/use-release";
import { useAuth } from "@/providers";

/**
 * Tells system administrators that a newer Strato release is out, and leads to
 * its release notes. Shows nothing while that isn't known, also when the control
 * plane can't reach GitHub or doesn't check.
 */
export function ReleaseNotice() {
  const { user } = useAuth();
  const { data } = useRelease(!!user?.isSystemAdmin);
  const release = data?.latestRelease;

  if (!user?.isSystemAdmin || !data?.updateAvailable || !release) return null;

  return (
    <a
      href={release.url}
      target="_blank"
      rel="noreferrer"
      title={`Running ${data.currentVersion}`}
      className="mt-3 flex items-center gap-2.5 rounded-[7px] border border-border px-[9px] py-2 text-xs leading-snug transition-colors hover:bg-muted"
    >
      <CircleArrowUp className="h-4 w-4 shrink-0" strokeWidth={1.6} />
      <span className="min-w-0 flex-1">
        <span className="block truncate font-semibold">
          Strato {release.version} is out
        </span>
        <span className="block text-muted-foreground">Release notes</span>
      </span>
      <ArrowUpRight
        className="h-3.5 w-3.5 shrink-0 text-muted-foreground"
        strokeWidth={1.6}
      />
    </a>
  );
}
