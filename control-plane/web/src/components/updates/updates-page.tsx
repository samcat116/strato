"use client";

import { ArrowUpRight, Loader2 } from "lucide-react";
import { toast } from "sonner";
import { PageSection } from "@/components/agents/detail-rows";
import { Button } from "@/components/ui/button";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { errorMessage } from "@/lib/errors";
import {
  useCheckReleaseHosts,
  useRelease,
  useReleaseHosts,
} from "@/lib/hooks/use-release";
import { summarize } from "./host-effects";
import { UpdateHosts } from "./update-hosts";

/** What an update changes and interrupts, to read before starting it. */
export function UpdatesPage() {
  const release = useRelease(true);
  const hostsQuery = useReleaseHosts();
  const check = useCheckReleaseHosts();

  const hosts = hostsQuery.data?.hosts ?? [];
  const version = hostsQuery.data?.version;
  const behind = hosts.filter((host) => host.state !== "current");
  const isChecking = hosts.some((host) => host.state === "checking");
  const isNewRelease = !!release.data?.updateAvailable;
  const notes = isNewRelease ? release.data?.latestRelease?.url : undefined;
  const summary = summarize(hosts);

  const checkHosts = async () => {
    try {
      await check.mutateAsync(undefined);
    } catch (error) {
      toast.error(errorMessage(error, "Failed to check the hosts"));
    }
  };

  return (
    <PageShell>
      <PageHeader
        title="Updates"
        description={
          release.data &&
          (isNewRelease && version
            ? `Strato ${version} is out. ${release.data.currentVersion} runs here.`
            : `Strato ${release.data.currentVersion} runs here.`)
        }
        actions={
          <>
            {notes && (
              <Button variant="outline" asChild>
                <a href={notes} target="_blank" rel="noreferrer">
                  Release Notes
                  <ArrowUpRight />
                </a>
              </Button>
            )}
            {behind.length > 0 && (
              <Button
                onClick={checkHosts}
                disabled={check.isPending || isChecking}
              >
                {(check.isPending || isChecking) && (
                  <Loader2 className="animate-spin" />
                )}
                {isChecking ? "Checking Hosts" : "Check Hosts"}
              </Button>
            )}
          </>
        }
      />

      <QueryErrorNotice
        resource="hosts"
        error={hostsQuery.error}
        hasData={hostsQuery.data !== undefined}
        onRetry={() => void hostsQuery.refetch()}
      />

      {hostsQuery.data && !version ? (
        <p className="text-muted-foreground">
          This build has no version, so there is nothing to compare it with.
        </p>
      ) : hostsQuery.data && behind.length === 0 && !isNewRelease ? (
        <p className="text-muted-foreground">
          {hosts.length > 0 && `All hosts run ${version}. `}There is nothing to
          update.
        </p>
      ) : (
        <>
          <PageSection title="What stops everywhere">
            <ul className="list-disc space-y-1 pl-5 text-sm">
              {isNewRelease && (
                <li>
                  This site and the API are away while the control plane is
                  updated, usually for about a minute. VMs and sandboxes keep
                  running.
                </li>
              )}
              {(!hostsQuery.data || behind.length > 0) && (
                <li>
                  Each host&apos;s agent restarts once, which takes at least 10
                  seconds. VMs on Linux hosts keep running. Until the agent is
                  back, their consoles and commands are disconnected, and they
                  can&apos;t look up names through Strato&apos;s DNS.
                </li>
              )}
            </ul>
          </PageSection>
          <PageSection
            title="Hosts"
            info="To check a host, its agent downloads the new version, asks it what it would change there, and removes it again. Nothing on the host changes."
          >
            {summary && <p className="mb-3 text-sm">{summary}</p>}
            <UpdateHosts hosts={hosts} isLoading={hostsQuery.isLoading} />
          </PageSection>
        </>
      )}
    </PageShell>
  );
}
