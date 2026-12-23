// Async VM operation endpoints (202 Accepted + polling)

import { api } from "./client";
import type { Operation } from "@/types/api";

export const operationsApi = {
  get(id: string): Promise<Operation> {
    return api.get<Operation>(`/api/operations/${id}`);
  },

  /** A VM's or sandbox's most recent operations, newest first. */
  listFor(
    kind: "vms" | "sandboxes",
    id: string,
    signal?: AbortSignal
  ): Promise<Operation[]> {
    return api.get<Operation[]>(`/api/${kind}/${id}/operations`, undefined, signal);
  },
};
