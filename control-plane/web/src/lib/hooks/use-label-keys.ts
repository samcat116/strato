import { useQuery } from "@tanstack/react-query";
import { api } from "@/lib/api/client";
import type { components } from "@/types/openapi";
import type { IAMNode } from "@/types/api";

export type LabelKey = components["schemas"]["LabelKey"];

/**
 * A project or an organization. With a folder, also the locks and rules that are
 * set in that folder count.
 */
export type LabelPlace = IAMNode & { folderId?: string };

/**
 * The labels in use around `place`, to suggest where one is typed, with the ones
 * that are locked or that access rules read first. Only somebody who may set
 * labels there is told, so pass undefined otherwise. Suggestions are a help:
 * without them, typing still works.
 */
export function useLabelKeys(place: LabelPlace | undefined): LabelKey[] {
  const { data } = useQuery({
    queryKey: ["label-keys", place?.type, place?.id, place?.folderId],
    queryFn: ({ signal }) =>
      api.get<{ items: LabelKey[] }>(
        `/api/${place!.type === "project" ? "projects" : "organizations"}/${place!.id}/label-keys`,
        place!.folderId ? { folder_id: place!.folderId } : undefined,
        signal
      ),
    enabled: !!place,
  });
  return data?.items ?? [];
}
