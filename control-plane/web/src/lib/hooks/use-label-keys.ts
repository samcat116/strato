import { useQuery } from "@tanstack/react-query";
import { api } from "@/lib/api/client";
import type { components } from "@/types/openapi";
import type { IAMNode } from "@/types/api";

export type LabelKey = components["schemas"]["LabelKey"];

/**
 * The labels in use around `place`, a project or an organization, to suggest
 * where one is typed. Only somebody who may set labels there is told, so pass
 * undefined otherwise. Suggestions are a help: without them, typing still works.
 */
export function useLabelKeys(place: IAMNode | undefined): LabelKey[] {
  const { data } = useQuery({
    queryKey: ["label-keys", place?.type, place?.id],
    queryFn: ({ signal }) =>
      api.get<{ items: LabelKey[] }>(
        `/api/${place!.type === "project" ? "projects" : "organizations"}/${place!.id}/label-keys`,
        undefined,
        signal
      ),
    enabled: !!place,
  });
  return data?.items ?? [];
}
