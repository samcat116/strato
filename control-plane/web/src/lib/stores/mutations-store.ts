// Client-side registry of in-flight resource mutations. Shared across VMs and
// sandboxes: components that fire a mutation `watch()` what came back, and the
// globally mounted MutationWatcher follows each entry to a terminal state and
// removes it. Everything held here is in flight by construction.
//
// Every mutation answers the same way (STR-147): 202 with `{resource,
// targetGeneration, mutationId}`. The outcome of each is read from the
// operations endpoint, by `mutationId`. The resource itself can't always answer:
// after a delete it is gone, and after a failure it settles back into its old
// state and forgets the failure (STR-460).

import { create } from "zustand";
import type {
  AcceptedMutation,
  OperationKind,
  OperationResourceKind,
} from "@/types/api";

export interface WatchedMutation {
  /**
   * What identifies this mutation to the server: the `resource_events` id the
   * 202 answered with, which is what `GET /api/operations/{id}` answers for.
   */
  mutationId: string;
  resourceKind: OperationResourceKind;
  resourceId: string;
  /** Drives the terminal toast's verb, and the spinner on the matching button. */
  kind: OperationKind;
  /** Captured at watch time so terminal toasts can name a resource that is now deleted. */
  resourceName: string;
}

interface MutationsState {
  watched: Record<string, WatchedMutation>;
  watch: (mutation: WatchedMutation) => void;
  unwatch: (mutationId: string) => void;
}

export const useMutationsStore = create<MutationsState>((set) => ({
  watched: {},
  watch: (mutation) =>
    set((state) => ({
      watched: { ...state.watched, [mutation.mutationId]: mutation },
    })),
  unwatch: (mutationId) =>
    set((state) => {
      const watched = { ...state.watched };
      delete watched[mutationId];
      return { watched };
    }),
}));

/** A watchable entry from a mutation's 202. */
export function acceptedMutation(
  accepted: AcceptedMutation<{ id?: string }>,
  options: {
    kind: OperationKind;
    resourceKind: OperationResourceKind;
    resourceName: string;
    /**
     * The resource's id, for DTOs that type it as optional — `Volume` does,
     * because the backend's model id is nullable until the row is inserted.
     * Callers that have the id in hand should pass it; the fallback exists for
     * the VM and sandbox DTOs, which type it as required.
     */
    resourceId?: string;
  }
): WatchedMutation {
  return {
    mutationId: accepted.mutationId,
    resourceKind: options.resourceKind,
    resourceId: options.resourceId ?? accepted.resource.id!,
    kind: options.kind,
    resourceName: options.resourceName,
  };
}

/** The watched in-flight mutation targeting a resource (VM or sandbox), if any. */
export function usePendingMutation(
  resourceId: string | undefined
): WatchedMutation | undefined {
  return useMutationsStore((state) =>
    resourceId
      ? Object.values(state.watched).find((m) => m.resourceId === resourceId)
      : undefined
  );
}
