"use client";

import { useState, type FormEvent } from "react";
import { useMutation, useQuery } from "@tanstack/react-query";
import { Terminal } from "lucide-react";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { DialogForm } from "@/components/ui/dialog-form";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { vmsApi } from "@/lib/api/vms";
import { sandboxesApi } from "@/lib/api/sandboxes";
import { operationsApi } from "@/lib/api/operations";
import { parseEnv } from "@/lib/env-lines";
import { errorMessage } from "@/lib/errors";
import { useIdempotencyKey } from "@/lib/hooks/use-idempotency-key";

export function RunCommand({
  kind,
  id,
  name,
  disabled,
}: {
  kind: "vm" | "sandbox";
  id: string;
  name: string;
  disabled: boolean;
}) {
  const [open, setOpen] = useState(false);
  const [args, setArgs] = useState("");
  const [env, setEnv] = useState("");
  const [workingDir, setWorkingDir] = useState("");
  const [timeout, setTimeoutSeconds] = useState("60");
  const [limit, setLimit] = useState("1048576");
  const withKey = useIdempotencyKey();
  const run = useMutation({
    gcTime: 0,
    retry: false,
    mutationFn: async () => {
      let command: unknown;
      try {
        command = JSON.parse(args);
      } catch {
        throw new Error("Enter the program and arguments as a JSON array.");
      }
      if (
        !Array.isArray(command) ||
        !command[0] ||
        !command.every((arg) => typeof arg === "string")
      )
        throw new Error("Enter a program followed by string arguments.");
      if (env.split("\n").some((line) => line.trim() && !/^[^=\s]+=/.test(line.trim())))
        throw new Error("Enter one KEY=value per line.");
      const request = {
        command,
        workingDir: workingDir.trim() || undefined,
        env: env.trim() ? parseEnv(env) : undefined,
      };
      return kind === "vm"
        ? withKey(JSON.stringify([id, request]), (key) =>
            vmsApi.runCommand(id, request, key)
          )
        : sandboxesApi.runCommand(id, {
            ...request,
            timeoutSeconds: Number(timeout),
            maxOutputBytes: Number(limit),
          });
    },
  });
  const accepted = run.data && "status" in run.data ? run.data : undefined;
  const poll = useQuery({
    queryKey: ["command-result", id, accepted?.id],
    enabled: !!accepted && accepted.status === "pending",
    queryFn: () => operationsApi.get(accepted!.id),
    refetchInterval: (query) => (query.state.data?.status === "pending" ? 1500 : false),
    gcTime: 0,
    retry: 2,
  });
  const operation = poll.data ?? accepted;
  const output = run.data && "sessionId" in run.data ? run.data : operation?.result;
  const busy = run.isPending || operation?.status === "pending";
  function submit(event: FormEvent) {
    event.preventDefault();
    if (!busy && !disabled) run.mutate();
  }
  return (
    <>
      <Button
        variant="outline"
        size="sm"
        disabled={disabled && !run.data && !run.isPending}
        onClick={() => setOpen(true)}
        title={
          disabled
            ? kind === "vm"
              ? "Requires a running VM with the guest agent enabled"
              : "Start the sandbox first"
            : undefined
        }
      >
        <Terminal /> {busy ? "View command" : "Run command"}
      </Button>
      <Dialog open={open} onOpenChange={setOpen}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Run command on {name}</DialogTitle>
            <DialogDescription>
              Runs without a terminal. The command continues if you close this window.{" "}
              {kind === "vm"
                ? "Arguments and up to 1 MiB of output are recorded."
                : "A suspended sandbox wakes first."}
            </DialogDescription>
          </DialogHeader>
          <DialogForm
            onSubmit={submit}
            footer={
              <div className="flex justify-end gap-2">
                <Button type="button" variant="outline" onClick={() => setOpen(false)}>
                  Close
                </Button>
                <Button type="submit" disabled={busy || disabled || !args.trim()}>
                  {busy ? "Running…" : "Run"}
                </Button>
              </div>
            }
          >
            <fieldset className="space-y-3" disabled={busy}>
              <Field
                id="run-argv"
                label="Command arguments"
                hint="JSON array beginning with the program’s absolute path."
              >
                <Input
                  id="run-argv"
                  className="font-mono"
                  required
                  placeholder='["/usr/bin/id"]'
                  value={args}
                  onChange={(e) => setArgs(e.target.value)}
                />
              </Field>
              <Field id="run-directory" label="Working directory (optional)">
                <Input
                  id="run-directory"
                  value={workingDir}
                  onChange={(e) => setWorkingDir(e.target.value)}
                />
              </Field>
              <Field id="run-env" label="Environment variables (optional)">
                <Textarea
                  id="run-env"
                  className="font-mono"
                  placeholder="KEY=value"
                  value={env}
                  onChange={(e) => setEnv(e.target.value)}
                />
              </Field>
              {kind === "sandbox" && (
                <div className="grid grid-cols-2 gap-3">
                  <Field id="run-timeout" label="Timeout (seconds)">
                    <Input
                      type="number"
                      required
                      min={1}
                      max={600}
                      id="run-timeout"
                      value={timeout}
                      onChange={(e) => setTimeoutSeconds(e.target.value)}
                    />
                  </Field>
                  <Field id="run-limit" label="Output limit (bytes)">
                    <Input
                      type="number"
                      required
                      min={1}
                      max={1048576}
                      id="run-limit"
                      value={limit}
                      onChange={(e) => setLimit(e.target.value)}
                    />
                  </Field>
                </div>
              )}
            </fieldset>
            {run.error && (
              <p role="alert" className="text-sm text-destructive">
                {errorMessage(run.error, "Command failed")}
              </p>
            )}
            {poll.error && (
              <p role="alert">
                Could not read operation {accepted?.id}.{" "}
                <Button type="button" variant="outline" onClick={() => void poll.refetch()}>
                  Retry status
                </Button>
              </p>
            )}
            {operation?.status === "failed" && (
              <p role="alert" className="text-destructive">
                {operation.error || "Command failed"}
              </p>
            )}
            {output && (
              <div className="space-y-2 text-sm" role="status">
                <p className="font-medium">
                  {"timedOut" in output && output.timedOut
                    ? "Timed out"
                    : output.exitCode === undefined
                      ? "No exit code"
                      : "Exit code " + output.exitCode}
                  {output.truncated && " · Output truncated"}
                </p>
                {(["stdout", "stderr"] as const).map((stream) => (
                  <div key={stream}>
                    {stream}
                    <pre className="max-h-48 overflow-auto rounded bg-muted p-3 text-xs">
                      {output[stream] || "(empty)"}
                    </pre>
                  </div>
                ))}
              </div>
            )}
          </DialogForm>
        </DialogContent>
      </Dialog>
    </>
  );
}
