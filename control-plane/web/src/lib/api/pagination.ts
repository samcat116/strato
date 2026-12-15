import { api } from "./client";
import type { CursorPage, Page } from "@/types/api";
import { LIST_PAGE_LIMIT } from "@/types/api";

/**
 * Fetches every page for views that still render a complete client-side list.
 *
 * The guard against an empty, incomplete page matters: without it, a malformed
 * pagination response would spin forever and turn a recoverable API problem
 * into an unbounded request loop.
 */
export async function listAllPages<T>(
  endpoint: string,
  params: Record<string, string> = {},
  signal?: AbortSignal
): Promise<T[]> {
  const items: T[] = [];
  let offset = 0;

  while (true) {
    const page = await api.get<Page<T>>(endpoint, {
      ...params,
      limit: LIST_PAGE_LIMIT,
      offset: String(offset),
    }, signal);

    if (page.items.length === 0) {
      if (offset < page.total) {
        throw new Error(
          `Pagination stalled for ${endpoint}: received an empty page at offset ${offset} of ${page.total}`
        );
      }
      return items;
    }

    items.push(...page.items);
    offset += page.items.length;

    if (offset >= page.total) {
      return items;
    }
  }
}

/**
 * The most requests one cursor walk may make before it gives up. Each request
 * is bounded on the server (STR-346), so this caps one refresh at
 * MAX_CURSOR_REQUESTS × that bound: a poll can never turn into an open-ended
 * request loop, even if the server keeps answering with sparse pages.
 */
export const MAX_CURSOR_REQUESTS = 200;

/**
 * Fetches a complete list by following `nextCursor` (STR-346).
 *
 * One refresh is one pass over the caller's candidates: each request picks up
 * where the previous one stopped instead of re-authorizing everything before
 * an offset. A page may be short or even empty while `nextCursor` is still
 * set; the walk ends only when the server omits it. A cursor that does not
 * advance, or a walk longer than MAX_CURSOR_REQUESTS, is an error rather than
 * a loop.
 */
export async function listAllCursorPages<T>(
  endpoint: string,
  params: Record<string, string> = {},
  signal?: AbortSignal
): Promise<T[]> {
  const items: T[] = [];
  let cursor = "";

  for (let request = 0; request < MAX_CURSOR_REQUESTS; request++) {
    const page = await api.get<CursorPage<T>>(endpoint, {
      ...params,
      limit: LIST_PAGE_LIMIT,
      cursor,
    }, signal);

    items.push(...page.items);
    if (!page.nextCursor) {
      return items;
    }
    if (page.nextCursor === cursor) {
      throw new Error(`Pagination stalled for ${endpoint}: the cursor did not advance`);
    }
    cursor = page.nextCursor;
  }

  throw new Error(
    `Pagination for ${endpoint} did not finish within ${MAX_CURSOR_REQUESTS} requests`
  );
}
