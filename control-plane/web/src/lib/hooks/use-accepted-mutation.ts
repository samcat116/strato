import { useRef, useState } from "react";
import { toast } from "sonner";
import { errorMessage } from "@/lib/errors";
import { useIdempotencyKey } from "@/lib/hooks/use-idempotency-key";
import {
  acceptedMutation,
  useMutationsStore,
} from "@/lib/stores/mutations-store";
import type {
  AcceptedMutation,
  OperationKind,
  OperationResourceKind,
} from "@/types/api";

/** What MutationWatcher should record about an accepted 202. */
export interface AcceptedMutationWatch {
  kind: OperationKind;
  resourceKind: OperationResourceKind;
  resourceName: string;
  /**
   * The resource's id, for DTOs that type it as optional (`Volume` does);
   * defaults to the id on the 202's resource.
   */
  resourceId?: string;
}

export interface RunAcceptedMutationOptions<Resource extends { id?: string }> {
  /** Stable fingerprint of the HTTP method, target, and request body. */
  intentKey: string;
  /** The 202-returning API call. */
  request: (idempotencyKey: string) => Promise<AcceptedMutation<Resource> | Resource>;
  /** A synchronous no-op records no mutation and must not start a watcher. */
  onUnchanged?: (resource: Resource) => void;
  /** The entry MutationWatcher follows to a terminal state. */
  watch: AcceptedMutationWatch;
  /** Fallback error-toast text, for failures that carry no message. */
  errorMessage: string;
  /** Optional success toast, shown before `onSuccess` runs. */
  successMessage?: string;
  /** Site-specific post-success behavior: closing dialogs, resetting forms, extra invalidations. */
  onSuccess?: (accepted: AcceptedMutation<Resource>) => void;
  /**
   * Intercepts a failure before the toast. Return true to mark it handled
   * (e.g. rendered inline) and suppress the default error toast.
   */
  onError?: (message: string) => boolean;
  /**
   * Names which button or row is busy while the request is in flight,
   * surfaced as `busyKey` — for components that spin one row of many.
   */
  busyKey?: string;
}

/**
 * The shared accepted-mutation flow (backend STR-147): fire a lifecycle call
 * that answers 202, hand the result to MutationWatcher — which follows it to a
 * terminal state and toasts the outcome — and absorb the busy-state
 * bookkeeping and error toast that every call site used to hand-roll. The
 * request itself only says the mutation was recorded; the terminal toast
 * always comes from the watcher.
 *
 * Errors go through `errorMessage`, so known backend strings surface
 * as actionable text instead of raw internals.
 */
export function useAcceptedMutation() {
  const watch = useMutationsStore((state) => state.watch);
  const [isLoading, setIsLoading] = useState(false);
  const [busyKey, setBusyKey] = useState<string | null>(null);
  const inFlight = useRef<Promise<void> | null>(null);
  const withKey = useIdempotencyKey();

  function run<Resource extends { id?: string }>(
    options: RunAcceptedMutationOptions<Resource>
  ): Promise<void> {
    // React state does not update soon enough to stop two submit events in the
    // same tick. Share the actual promise so a double click remains one form
    // submission and therefore one idempotency key.
    if (inFlight.current) return inFlight.current;

    const promise = (async () => {
      setIsLoading(true);
      setBusyKey(options.busyKey ?? null);
      try {
        const result = await withKey(options.intentKey, options.request);
        if (!("mutationId" in result) || !("resource" in result)) {
          options.onUnchanged?.(result as Resource);
          return;
        }
        const accepted = result as AcceptedMutation<Resource>;
        watch(acceptedMutation(accepted, options.watch));
        if (options.successMessage) {
          toast.success(options.successMessage);
        }
        options.onSuccess?.(accepted);
      } catch (error) {
        const message = errorMessage(error, options.errorMessage);
        if (!options.onError?.(message)) {
          toast.error(message);
        }
      } finally {
        setIsLoading(false);
        setBusyKey(null);
        inFlight.current = null;
      }
    })();
    inFlight.current = promise;
    return promise;
  }

  return { isLoading, busyKey, run };
}
