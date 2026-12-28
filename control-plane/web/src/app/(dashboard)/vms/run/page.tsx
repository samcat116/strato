"use client";

import { useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { Loader2 } from "lucide-react";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Card,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { DetailPageHeader } from "@/components/ui/detail-page-shell";
import { WithInfo } from "@/components/ui/info-tip";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { PageShell } from "@/components/ui/page-header";
import { apiClient } from "@/lib/api/client";
import { errorMessage } from "@/lib/errors";
import { formatDateTime } from "@/lib/format-time";
import type { components } from "@/types/openapi";

type Fleet = components["schemas"]["VMFleetRun"];
type Operation = components["schemas"]["ResourceOperation"];

function OutputBlock({ label, value }: { label: string; value: string }) {
  if (!value) return null;
  return (
    <div className="space-y-1">
      <p className="text-xs font-medium text-muted-foreground">{label}</p>
      <pre className="max-h-64 overflow-auto rounded-md border bg-muted/40 p-3 font-mono text-xs whitespace-pre-wrap">
        {value}
      </pre>
    </div>
  );
}

export default function FleetRunPage() {
  const [selector, setSelector] = useState("");
  const [argv, setArgv] = useState('["/usr/bin/id"]');
  const [preview, setPreview] = useState<Fleet>();
  const [runID, setRunID] = useState("");
  const [resumeID, setResumeID] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [fullOutput, setFullOutput] = useState<Record<string, Operation>>({});
  const result = useQuery({
    queryKey: ["vm-fleet-run", runID],
    enabled: !!runID,
    queryFn: () =>
      apiClient<Fleet>(`/api/vm-fleet-runs/${encodeURIComponent(runID)}`),
    refetchInterval: (query) => (query.state.data?.complete ? false : 2000),
  });
  const fleet = runID ? result.data : preview;

  async function resolve() {
    setBusy(true);
    setError("");
    setPreview(undefined);
    setRunID("");
    try {
      const command: unknown = JSON.parse(argv);
      if (
        !Array.isArray(command) ||
        !command.length ||
        !command.every((value) => typeof value === "string")
      ) {
        throw new Error("Enter a non-empty JSON array of command arguments.");
      }
      setPreview(
        await apiClient<Fleet>("/api/vm-fleet-runs", {
          method: "POST",
          body: JSON.stringify({ selector, command }),
        })
      );
    } catch (cause) {
      setError(errorMessage(cause, "Could not resolve selector."));
    } finally {
      setBusy(false);
    }
  }

  async function confirm() {
    const candidate = preview ?? result.data;
    if (!candidate || candidate.confirmed) return;
    setBusy(true);
    setError("");
    try {
      const accepted = await apiClient<Fleet>(
        `/api/vm-fleet-runs/${candidate.id}/confirm`,
        {
          method: "POST",
          body: JSON.stringify({
            vmIDs: candidate.entries.map((entry) => entry.vmID),
          }),
        }
      );
      setPreview(undefined);
      setRunID(accepted.id);
      setResumeID(accepted.id);
    } catch (cause) {
      setError(errorMessage(cause, "Could not confirm fleet run."));
    } finally {
      setBusy(false);
    }
  }

  async function loadFullOutput(operationID: string) {
    try {
      const full = await apiClient<Operation>(`/api/operations/${operationID}`);
      setFullOutput((previous) => ({ ...previous, [operationID]: full }));
    } catch (cause) {
      setError(errorMessage(cause, "Could not load output."));
    }
  }

  const shownError =
    error || (result.error ? errorMessage(result.error, "Request failed") : "");

  return (
    <PageShell>
      <DetailPageHeader
        backHref="/vms"
        backLabel="Back to Virtual Machines"
        title="Fleet Command"
        info="Run one recorded command across up to 100 VMs. Accepted commands continue if you leave this page."
      />

      <Card>
        <CardHeader>
          <CardTitle
            className="text-lg font-semibold"
            info="Review the exact command and targets before confirming."
          >
            New run
          </CardTitle>
        </CardHeader>
        <CardContent>
          <form
            className="space-y-4"
            onSubmit={(event) => {
              event.preventDefault();
              void resolve();
            }}
          >
            <div className="space-y-2">
              <WithInfo
                label="Selector"
                info="Use a project with optional environment and tag filters, or ids=<uuid;uuid> for an explicit list."
              >
                <Label htmlFor="fleet-selector">Selector</Label>
              </WithInfo>
              <Input
                id="fleet-selector"
                className="font-mono"
                value={selector}
                onChange={(event) => {
                  setSelector(event.target.value);
                  setPreview(undefined);
                }}
                placeholder="project=<uuid>,environment=production,tag:role=web"
              />
            </div>
            <div className="space-y-2">
              <WithInfo
                label="Command arguments"
                info="A JSON array, starting with the program's absolute path."
              >
                <Label htmlFor="fleet-command">Command arguments</Label>
              </WithInfo>
              <Input
                id="fleet-command"
                className="font-mono"
                value={argv}
                onChange={(event) => {
                  setArgv(event.target.value);
                  setPreview(undefined);
                }}
              />
            </div>
            <Button type="submit" disabled={busy}>
              {busy && <Loader2 className="animate-spin" />}
              Resolve targets
            </Button>
          </form>
        </CardContent>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle
            className="text-lg font-semibold"
            info="Load the results of a run by the ID shown when it was resolved."
          >
            Earlier run
          </CardTitle>
        </CardHeader>
        <CardContent>
          <div className="flex items-end gap-2">
            <div className="flex-1 space-y-2">
              <Label htmlFor="fleet-run-id">Saved fleet run ID</Label>
              <Input
                id="fleet-run-id"
                className="font-mono"
                value={resumeID}
                onChange={(event) => setResumeID(event.target.value)}
              />
            </div>
            <Button
              variant="outline"
              disabled={busy || !resumeID}
              onClick={() => {
                setPreview(undefined);
                setRunID(resumeID);
              }}
            >
              Load results
            </Button>
          </div>
        </CardContent>
      </Card>

      {shownError && (
        <p role="alert" className="text-sm text-destructive">
          {shownError}
        </p>
      )}

      {fleet && (
        <Card>
          <CardHeader>
            <CardTitle className="flex flex-wrap items-center gap-2 text-lg font-semibold">
              Run
              <Badge variant={fleet.confirmed ? "secondary" : "outline"}>
                {fleet.complete
                  ? "Complete"
                  : fleet.confirmed
                    ? "Running"
                    : "Awaiting confirmation"}
              </Badge>
            </CardTitle>
            <CardDescription className="font-mono text-xs">
              {fleet.id}
            </CardDescription>
          </CardHeader>
          <CardContent className="space-y-4">
            <pre className="rounded-md border bg-muted/40 p-3 font-mono text-xs whitespace-pre-wrap">
              {JSON.stringify(fleet.command)}
            </pre>
            {!fleet.confirmed && (
              <p className="text-sm text-muted-foreground">
                Preview expires at {formatDateTime(fleet.deadline)}. VMs without
                command permission are skipped; eligibility and permissions are
                checked again at confirmation.
              </p>
            )}
            <div className="divide-y rounded-lg border">
              {fleet.entries.map((entry) => {
                const operation =
                  (entry.operationID && fullOutput[entry.operationID]) ||
                  fleet.operations.find((item) => item.id === entry.operationID);
                const reason = entry.reason || operation?.error;
                return (
                  <article key={entry.vmID} className="space-y-3 p-4">
                    <div className="flex flex-wrap items-center justify-between gap-2">
                      <p className="font-medium">
                        {entry.name ?? "Missing or inaccessible VM"} ·{" "}
                        {entry.vmID}
                      </p>
                      <Badge variant="outline">
                        {operation?.status ?? entry.state}
                        {operation?.result?.exitCode !== undefined
                          ? ` · Exit ${operation.result.exitCode}`
                          : ""}
                      </Badge>
                    </div>
                    {reason && (
                      <p className="text-sm text-muted-foreground">{reason}</p>
                    )}
                    {operation?.result && (
                      <>
                        <OutputBlock
                          label="stdout"
                          value={operation.result.stdout}
                        />
                        <OutputBlock
                          label="stderr"
                          value={operation.result.stderr}
                        />
                        {operation.result.truncated && (
                          <div className="flex items-center gap-3 text-sm text-warning">
                            Output truncated
                            {entry.operationID &&
                              !fullOutput[entry.operationID] && (
                                <Button
                                  size="sm"
                                  variant="outline"
                                  onClick={() =>
                                    void loadFullOutput(entry.operationID!)
                                  }
                                >
                                  Load full captured output
                                </Button>
                              )}
                          </div>
                        )}
                      </>
                    )}
                    {entry.operationID && (
                      <p className="font-mono text-xs text-muted-foreground">
                        Operation {entry.operationID}
                      </p>
                    )}
                  </article>
                );
              })}
            </div>
            {!fleet.confirmed && (
              <Button
                onClick={() => void confirm()}
                disabled={
                  busy || !fleet.entries.some((entry) => entry.state === "ready")
                }
              >
                Confirm and run on these VMs
              </Button>
            )}
          </CardContent>
        </Card>
      )}
    </PageShell>
  );
}
