import { listAllPages } from "./pagination";
import type { components } from "@/types/openapi";

type Schema<Name extends keyof components["schemas"]> = components["schemas"][Name];

export type Bucket = Schema<"Bucket">;

export const bucketsApi = {
  list: (projectId: string, signal?: AbortSignal) =>
    listAllPages<Bucket>("/api/buckets", { project_id: projectId }, signal),
};
