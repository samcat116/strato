"use client";

import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { CLISessionTable } from "@/components/cli-sessions";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { useCLISessions } from "@/lib/hooks";

export default function CLISessionsPage() {
  const { data: sessions = [], isLoading, isLoadingError, error, refetch } = useCLISessions();

  return (
    <PageShell>
      <PageHeader
        title="CLI Sessions"
        description={
          <>
            Devices signed in with <code className="font-mono">strato login</code>.
            Revoking a session signs that device out immediately.
          </>
        }
      />

      <QueryErrorNotice
        resource="CLI sessions"
        error={error}
        hasData={!isLoadingError}
        onRetry={() => void refetch()}
      />

      <Card className="bg-card border-border">
        <CardHeader>
          <CardTitle className="text-lg font-semibold text-foreground">
            Active Sessions
          </CardTitle>
        </CardHeader>
        <CardContent>
          <CLISessionTable sessions={sessions} isLoading={isLoading} />
        </CardContent>
      </Card>
    </PageShell>
  );
}
