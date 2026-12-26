"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import Link from "next/link";
import { ArrowLeft, ExternalLink } from "lucide-react";

import { Button } from "@/components/ui/button";
import { sandboxesApi } from "@/lib/api/sandboxes";
import { errorMessage } from "@/lib/errors";

/** A browser that refuses the preview's cookie is sent back here at once. */
const LOOP_WINDOW_MS = 10_000;

/**
 * Takes the browser to a sandbox preview. The preview's own server sends
 * people here when they are not signed in to it.
 */
export function SandboxPreviewLauncher({
  sandboxId,
  port,
  path,
}: {
  sandboxId: string;
  port: number;
  path: string;
}) {
  const [problem, setProblem] = useState<string | null>(null);
  const hasStarted = useRef(false);

  const open = useCallback(async () => {
    setProblem(null);
    try {
      const preview = await sandboxesApi.openPreview(sandboxId, port, path);
      window.location.replace(preview.url);
    } catch (error) {
      setProblem(
        errorMessage(error, "The preview could not be opened.", {
          forbidden: "Opening a sandbox's ports needs the permission to run commands in it.",
        })
      );
    }
  }, [sandboxId, port, path]);

  useEffect(() => {
    if (hasStarted.current) return;
    hasStarted.current = true;
    const key = `sandbox-preview:${sandboxId}:${port}`;
    const last = Number(sessionStorage.getItem(key));
    sessionStorage.setItem(key, String(Date.now()));
    if (Date.now() - last < LOOP_WINDOW_MS) {
      // eslint-disable-next-line react-hooks/set-state-in-effect -- sessionStorage exists only in the browser
      setProblem("Your browser came straight back from the preview. It may be blocking the preview's cookie.");
    } else {
      void open();
    }
  }, [open, sandboxId, port]);

  return (
    <div className="mx-auto flex max-w-lg flex-col items-center gap-4 py-12 text-center">
      <ExternalLink className="h-10 w-10 text-muted-foreground" />
      <h1 className="text-xl font-semibold text-foreground">
        {problem ? `Port ${port} is not open` : `Opening port ${port}…`}
      </h1>
      {problem && (
        <>
          <p role="alert" className="text-sm text-muted-foreground">
            {problem}
          </p>
          <div className="flex flex-wrap justify-center gap-2">
            <Button onClick={() => void open()}>Try Again</Button>
            <Button asChild variant="outline">
              <Link href={`/sandboxes/${encodeURIComponent(sandboxId)}`}>
                <ArrowLeft />
                Go to Sandbox
              </Link>
            </Button>
          </div>
        </>
      )}
    </div>
  );
}
