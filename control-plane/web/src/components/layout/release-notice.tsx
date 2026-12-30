"use client";

import Link from "next/link";
import { ArrowUpRight, CircleArrowUp } from "lucide-react";
import { useRelease } from "@/lib/hooks/use-release";
import { useAuth } from "@/providers";

/**
 * Tells system administrators that a newer Strato release is out, and leads to
 * what it changes and to its release notes. Shows nothing while that isn't
 * known, also when the control plane can't reach GitHub or doesn't check.
 */
export function ReleaseNotice() {
  const { user } = useAuth();
  const { data } = useRelease(!!user?.isSystemAdmin);
  const release = data?.latestRelease;

  if (!user?.isSystemAdmin || !data?.updateAvailable || !release) return null;

  return (
    <div className="mt-3 flex gap-2.5 rounded-[7px] border border-border px-[9px] py-2 text-xs leading-snug">
      <CircleArrowUp className="mt-px h-4 w-4 shrink-0" strokeWidth={1.6} />
      <div className="min-w-0 flex-1">
        <Link
          href="/admin/updates"
          title={`Running ${data.currentVersion}`}
          className="block truncate font-semibold hover:underline"
        >
          Strato {release.version} is out
        </Link>
        <a
          href={release.url}
          target="_blank"
          rel="noreferrer"
          className="inline-flex items-center gap-0.5 text-muted-foreground hover:text-foreground hover:underline"
        >
          Release notes
          <ArrowUpRight className="h-3 w-3" strokeWidth={1.6} />
        </a>
      </div>
    </div>
  );
}
