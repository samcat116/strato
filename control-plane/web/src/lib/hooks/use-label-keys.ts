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

export type OwnLabel = components["schemas"]["OwnLabelList"]["items"][number];

interface OwnLabels {
  /** Undefined while loading, after a failure, and without a project. */
  labels?: OwnLabel[];
  isLoading: boolean;
  isError: boolean;
}

/**
 * The labels that the user's groups have, which they may give to something new in a
 * project without the permission to change labels. `container` is what it is
 * created in, where a zone's own policies count for its records.
 */
export function useOwnLabels(
  projectId: string | undefined,
  container?: IAMNode
): OwnLabels {
  const zoneId = container?.type === "dns_zone" ? container.id : undefined;
  const { data, isLoading, isError } = useQuery({
    queryKey: ["own-labels", projectId, zoneId],
    queryFn: ({ signal }) =>
      api.get<{ items: OwnLabel[] }>(
        `/api/projects/${projectId}/own-labels`,
        zoneId ? { dns_zone_id: zoneId } : undefined,
        signal
      ),
    enabled: !!projectId,
    // A form waits for the answer.
    retry: 1,
  });
  return { labels: data?.items, isLoading, isError };
}
