"use client";

import { useEffect, useMemo, useState, type ComponentProps, type ReactNode } from "react";
import { ChevronLeft, ChevronRight, Search } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { MetadataFilterBar } from "@/components/metadata/metadata-filter-bar";
import {
  formatMetadataFilter,
  matchesFilters,
  parseMetadataFilter,
  type Metadata,
  type MetadataFilter,
} from "@/lib/metadata";

const DEFAULT_PAGE_SIZE = 25;

function initialURLState() {
  if (typeof window === "undefined") return { query: "", page: 1 };
  const params = new URLSearchParams(window.location.search);
  const parsedPage = Number(params.get("page"));
  return {
    query: params.get("q") ?? "",
    page: Number.isInteger(parsedPage) && parsedPage > 0 ? parsedPage : 1,
  };
}

/** What is searched for and on which page, starting from the page's address. */
function useListPosition() {
  const [initial] = useState(() => initialURLState());
  const [query, setQueryState] = useState(initial.query);
  const [page, setPage] = useState(initial.page);
  const setQuery = (value: string) => {
    setQueryState(value);
    setPage(1);
  };
  return { query, setQuery, page, setPage };
}

function useListAddress(query: string, page: number) {
  useEffect(() => {
    const url = new URL(window.location.href);
    if (query.trim()) url.searchParams.set("q", query.trim());
    else url.searchParams.delete("q");
    if (page > 1) url.searchParams.set("page", String(page));
    else url.searchParams.delete("page");
    window.history.replaceState(window.history.state, "", url);
  }, [query, page]);
}

/** An opaque position belongs to one search. Reset it in the same event
 * that changes the search so no request mixes old and new parameters. */
export function useCursorResourceList() {
  const [query, setQuery] = useState(() => initialURLState().query);
  const [history, setHistory] = useState([""]);
  const { bar } = useMetadataFilters([]);
  useListAddress(query, 1);
  return {
    cursor: history[history.length - 1],
    query,
    filters: bar.filters.map(formatMetadataFilter),
    controls: (items: Metadata[], nextCursor?: string) => ({
      query,
      onQueryChange: (next: string) => {
        setHistory([""]);
        setQuery(next);
      },
      metadataFilter: {
        filters: bar.filters,
        items,
        onChange: (next: MetadataFilter[]) => {
          setHistory([""]);
          bar.onChange(next);
        },
      },
      page: history.length,
      totalPages: history.length + (nextCursor ? 1 : 0),
      onPageChange: (page: number) => {
        if (page < history.length) setHistory(history.slice(0, -1));
        else if (nextCursor) setHistory([...history, nextCursor]);
      },
      pageSize: items.length,
      filteredCount: items.length,
      totalCount: items.length,
      cursorMode: true,
    }),
  };
}

/** For a list that the server searches and pages: ask it for `page` of `query`. */
export function useServerResourceList(pageSize = DEFAULT_PAGE_SIZE) {
  const { query, setQuery, page, setPage } = useListPosition();
  useListAddress(query, page);
  return {
    query,
    page,
    setPage,
    pageSize,
    /** Everything `ResourceListControls` needs besides its label. */
    controls: (total: number) => ({
      query,
      onQueryChange: setQuery,
      page,
      onPageChange: setPage,
      totalPages: Math.max(1, Math.ceil(total / pageSize)),
      filteredCount: total,
      totalCount: total,
      pageSize,
    }),
  };
}

export function useResourceList<T>(
  items: T[],
  searchText: (item: T) => string,
  pageSize = DEFAULT_PAGE_SIZE
) {
  const { query, setQuery, page, setPage } = useListPosition();
  const normalizedQuery = query.trim().toLocaleLowerCase();
  const filteredItems = useMemo(
    () =>
      normalizedQuery
        ? items.filter((item) =>
            searchText(item).toLocaleLowerCase().includes(normalizedQuery)
          )
        : items,
    [items, normalizedQuery, searchText]
  );
  const totalPages = Math.max(1, Math.ceil(filteredItems.length / pageSize));
  const currentPage = Math.min(page, totalPages);
  const pageItems = filteredItems.slice(
    (currentPage - 1) * pageSize,
    currentPage * pageSize
  );

  useListAddress(query, currentPage);

  return {
    /** Everything `ResourceListControls` needs besides its label. */
    controls: {
      query,
      onQueryChange: setQuery,
      page: currentPage,
      onPageChange: setPage,
      totalPages,
      filteredCount: filteredItems.length,
      totalCount: items.length,
      pageSize,
    },
    pageItems,
    /** Everything the search leaves, on all pages. */
    filteredItems,
  };
}

function initialFilters(): MetadataFilter[] {
  if (typeof window === "undefined") return [];
  return new URLSearchParams(window.location.search)
    .getAll("filter")
    .flatMap((text) => parseMetadataFilter(text) ?? []);
}

/**
 * Finding by label and annotation in a list with controls of its own; the rest
 * use `useLabeledResourceList`. The filters are in the page's address, in the
 * form the API takes them.
 */
export function useMetadataFilters<T extends Metadata>(items: T[]) {
  const [filters, setFilters] = useState(initialFilters);
  const matching = useMemo(
    () => (filters.length > 0 ? items.filter((item) => matchesFilters(item, filters)) : items),
    [items, filters]
  );

  useEffect(() => {
    const url = new URL(window.location.href);
    url.searchParams.delete("filter");
    for (const filter of filters) {
      url.searchParams.append("filter", formatMetadataFilter(filter));
    }
    window.history.replaceState(window.history.state, "", url);
  }, [filters]);

  return {
    matching,
    /** The props of `MetadataFilterBar`. */
    bar: {
      filters,
      onChange: setFilters,
      items: items as Metadata[],
    },
  };
}

/** `useResourceList` for resources that can also be found by label. */
export function useLabeledResourceList<T extends Metadata>(
  items: T[],
  searchText: (item: T) => string,
  pageSize?: number
) {
  const { matching, bar } = useMetadataFilters(items);
  const list = useResourceList(matching, searchText, pageSize);
  return {
    ...list,
    controls: {
      ...list.controls,
      totalCount: items.length,
      metadataFilter: {
        ...bar,
        onChange: (next: MetadataFilter[]) => {
          bar.onChange(next);
          list.controls.onPageChange(1);
        },
      },
    },
  };
}

interface ResourceListControlsProps {
  label: string;
  query: string;
  onQueryChange: (query: string) => void;
  page: number;
  onPageChange: (page: number) => void;
  totalPages: number;
  filteredCount: number;
  totalCount: number;
  pageSize: number;
  cursorMode?: boolean;
  /** From `useLabeledResourceList`: finding by label and annotation. */
  metadataFilter?: ComponentProps<typeof MetadataFilterBar>;
  /** Another filter, beside the search box. */
  children?: ReactNode;
}

export function ResourceListControls({
  label,
  query,
  onQueryChange,
  page,
  onPageChange,
  totalPages,
  filteredCount,
  totalCount,
  pageSize,
  cursorMode,
  metadataFilter,
  children,
}: ResourceListControlsProps) {
  const first = filteredCount === 0 ? 0 : (page - 1) * pageSize + 1;
  const last = Math.min(page * pageSize, filteredCount);

  return (
    <div className="mb-4 flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
      <div className="flex min-w-0 flex-1 flex-wrap items-center gap-2">
        <div className="relative w-full sm:w-80">
          <Search aria-hidden="true" className="absolute left-3 top-2.5 h-4 w-4 text-muted-foreground" />
          <Input
            type="search"
            aria-label={`Search ${label}`}
            placeholder={`Search ${label}…`}
            value={query}
            onChange={(event) => onQueryChange(event.target.value)}
            className="pl-9"
          />
        </div>
        {children}
        {/* Its parts take their places beside the search box. */}
        {metadataFilter && <MetadataFilterBar {...metadataFilter} className="contents" />}
      </div>
      <div className="flex items-center justify-between gap-3 text-sm text-muted-foreground sm:h-9 sm:justify-end">
        <span aria-live="polite">
          {cursorMode ? `Page ${page} · ${filteredCount} shown` : `${first}–${last} of ${filteredCount}`}
          {filteredCount !== totalCount ? ` (${totalCount} total)` : ""}
        </span>
        <div className="flex gap-1">
          <Button
            type="button"
            variant="outline"
            size="icon"
            aria-label="Previous page"
            disabled={page <= 1}
            onClick={() => onPageChange(page - 1)}
          >
            <ChevronLeft className="h-4 w-4" />
          </Button>
          <Button
            type="button"
            variant="outline"
            size="icon"
            aria-label="Next page"
            disabled={page >= totalPages}
            onClick={() => onPageChange(page + 1)}
          >
            <ChevronRight className="h-4 w-4" />
          </Button>
        </div>
      </div>
    </div>
  );
}
