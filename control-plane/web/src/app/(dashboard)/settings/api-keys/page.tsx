"use client";

import { useState } from "react";
import { Plus } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { APIKeyTable, CreateAPIKeyDialog } from "@/components/api-keys";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { useAPIKeys } from "@/lib/hooks";

export default function APIKeysPage() {
  const [createOpen, setCreateOpen] = useState(false);
  const { data: apiKeys = [], isLoading, isLoadingError, error, refetch } = useAPIKeys();

  return (
    <PageShell>
      <PageHeader
        title="API Keys"
        description="Manage API keys for programmatic access to the Strato API"
        actions={
          <Button onClick={() => setCreateOpen(true)}>
              <Plus />
              Create API Key
            </Button>
        }
      />

      <QueryErrorNotice
        resource="API keys"
        error={error}
        hasData={!isLoadingError}
        onRetry={() => void refetch()}
      />

      {/* Key List */}
      <Card className="bg-card border-border">
        <CardHeader>
          <CardTitle className="text-lg font-semibold text-foreground">
            Your API Keys
          </CardTitle>
        </CardHeader>
        <CardContent>
          <APIKeyTable apiKeys={apiKeys} isLoading={isLoading} />
        </CardContent>
      </Card>

      {/* Create Dialog */}
      <CreateAPIKeyDialog open={createOpen} onOpenChange={setCreateOpen} />
    </PageShell>
  );
}
