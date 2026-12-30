"use client";

import { useEffect, useMemo, useState } from "react";
import { useRouter } from "next/navigation";
import { useQuery } from "@tanstack/react-query";
import {
  FolderKanban,
  Rows3,
  Search,
  type LucideIcon,
} from "lucide-react";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogTitle,
} from "@/components/ui/dialog";
import { toast } from "sonner";
import { errorMessage } from "@/lib/errors";
import { cn } from "@/lib/utils";
import { hierarchyApi } from "@/lib/api/hierarchy";
import { useAuth, useOrganization } from "@/providers";
import { flattenNav, visibleNav } from "./nav";

const RESULT_LIMIT = 12;
const SEARCH_BATCH_TIMEOUT_MS = 5_000;

function matchRank(label: string, query: string) {
  const name = label.toLowerCase();
  if (name === query) return 0;
  if (name.startsWith(query)) return 1;
  return name.includes(query) ? 2 : 3;
}

interface PaletteEntry {
  key: string;
  label: string;
  hint: string;
  href: string;
  icon: LucideIcon;
  orgId?: string;
}

export function movePaletteSelection(
  current: number,
  direction: "next" | "previous",
  itemCount: number
): number {
  if (itemCount <= 0) return 0;
  const bounded = Math.min(Math.max(current, 0), itemCount - 1);
  return direction === "next"
    ? Math.min(bounded + 1, itemCount - 1)
    : Math.max(bounded - 1, 0);
}

export function CommandPalette() {
  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState("");
  const [selected, setSelected] = useState(0);
  const router = useRouter();
  const { user } = useAuth();

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "k" && (e.metaKey || e.ctrlKey)) {
        e.preventDefault();
        setOpen((o) => !o);
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, []);

  // Search through the bounded, permission-filtered server endpoint instead of
  // downloading every VM and agent whenever the palette opens.
  const [global, setGlobal] = useState(false);
  const [switching, setSwitching] = useState(false);
  const { currentOrg, organizations = [], switchOrg, isLoading: orgLoading } = useOrganization();
  const organizationId = currentOrg?.id;

  const scope = global ? organizations : currentOrg ? [currentOrg] : [];
  const normalizedQuery = query.trim();
  const {
    data: hierarchySearch,
    error: hierarchySearchError,
    isFetching: hierarchySearchFetching,
    refetch: retryHierarchySearch,
  } = useQuery({
    queryKey: ["hierarchy-search", scope.map((org) => org.id), normalizedQuery],
    queryFn: async ({ client, queryKey, signal }) => {
      // Global search lacks VMs and the owning org. Keep fan-out bounded.
      const q = normalizedQuery.toLowerCase();
      const matches = [];
      const failures: string[] = [];
      for (let i = 0; i < scope.length; i += 4) {
        const chunk = scope.slice(i, i + 4);
        const batchSignal =
          scope.length > 1
            ? AbortSignal.any([signal, AbortSignal.timeout(SEARCH_BATCH_TIMEOUT_MS)])
            : signal;
        const batch = await Promise.allSettled(
          chunk.map(async (org) => {
            const page = await hierarchyApi.search(org.id, normalizedQuery, undefined, batchSignal);
            return page.results.map((result) => ({ ...result, org }));
          })
        );
        signal.throwIfAborted();
        for (const [index, result] of batch.entries()) {
          if (result.status === "fulfilled") {
            matches.push(...result.value);
          } else if (scope.length === 1) throw result.reason;
          else failures.push(chunk[index].name);
        }
        // Later organizations can have exact names even when descriptions
        // filled the first batch. Keep the best candidates after each batch.
        matches.sort((a, b) => matchRank(a.name, q) - matchRank(b.name, q));
        matches.splice(RESULT_LIMIT);
        if (i + chunk.length < scope.length) {
          // Publish a snapshot, but keep it stale so an interrupted search
          // runs again if the user returns to this query.
          client.setQueryData(
            queryKey,
            { matches: [...matches], failures: [...failures] },
            { updatedAt: 0 }
          );
        }
      }
      return { matches, failures };
    },
    enabled: open && !orgLoading && !!organizationId && normalizedQuery.length >= 2,
    staleTime: 30_000,
  });

  const isAdmin = user?.isSystemAdmin ?? false;

  const entries = useMemo<PaletteEntry[]>(() => {
    const pages = visibleNav(isAdmin).flatMap((section) =>
      flattenNav([section]).map((item) => ({
        key: `page:${item.href}`,
        label: item.label,
        // Two sections can have a page with the same name, such as Audit Log.
        hint: item === section ? "Page" : section.label,
        href: item.href!,
        icon: item.icon,
      }))
    );
    const results = (hierarchySearch?.matches ?? []).map((result) => ({
      key: `${result.org.id}:${result.type}:${result.id}`,
      orgId: result.org.id,
      label: result.name,
      hint:
        (global ? result.org.name + " · " : "") +
        (result.type === "vm" ? "VM" : result.type === "project" ? "Project" : "Folder"),
      href:
        result.type === "vm"
          ? `/vms/${result.id}`
          : result.type === "project"
            ? `/projects/${result.id}`
            : `/folders/${result.id}`,
      icon: result.type === "vm" ? Rows3 : FolderKanban,
    }));
    return [...pages, ...results];
  }, [hierarchySearch, isAdmin, global]);

  const filtered = useMemo(() => {
    const q = query.trim().toLowerCase();
    // The server also matches descriptions.
    return entries
      .filter((e) => e.orgId || e.label.toLowerCase().includes(q))
      .sort((a, b) => matchRank(a.label, q) - matchRank(b.label, q))
      .slice(0, RESULT_LIMIT);
  }, [entries, query]);
  const activeIndex =
    filtered.length === 0 ? -1 : Math.min(selected, filtered.length - 1);
  const searchesResources =
    !!organizationId && normalizedQuery.length >= 2;

  const openEntry = async (entry: PaletteEntry | undefined) => {
    if (!entry || switching) return;
    if (entry.orgId && entry.orgId !== organizationId) {
      setSwitching(true);
      try {
        await switchOrg(entry.orgId);
      } catch (error) {
        toast.error(errorMessage(error, "Could not switch organization"));
        return;
      } finally {
        setSwitching(false);
      }
    }
    onOpenChange(false);
    router.push(entry.href);
  };

  const onOpenChange = (next: boolean) => {
    setOpen(next);
    if (!next) {
      setQuery("");
      setSelected(0);
    }
  };

  return (
    <>
      <button
        onClick={() => setOpen(true)}
        aria-label="Open search"
        className="flex h-8 w-9 items-center justify-center gap-2 rounded-[7px] border border-border bg-background px-2.5 text-[12.5px] text-muted-foreground transition-colors hover:bg-accent sm:w-64 sm:justify-start"
      >
        <Search className="h-3.5 w-3.5" strokeWidth={1.6} />
        <span className="hidden flex-1 text-left sm:block">Search…</span>
        <span className="hidden rounded border border-border bg-card px-1.5 py-px text-[10.5px] sm:block">
          ⌘K
        </span>
      </button>
      <Dialog open={open} onOpenChange={onOpenChange}>
        <DialogContent className="top-[20%] translate-y-0 gap-0 overflow-hidden p-0 sm:max-w-lg">
          <DialogTitle className="sr-only">Search</DialogTitle>
          <DialogDescription className="sr-only">
            Search dashboard pages and resources, then choose a result to navigate.
          </DialogDescription>
          <div className="flex items-center gap-2 border-b border-border px-3">
            <Search className="h-4 w-4 shrink-0 text-muted-foreground" strokeWidth={1.6} />
            <input
              autoFocus
              value={query}
              onChange={(e) => {
                setQuery(e.target.value);
                setSelected(0);
              }}
              onKeyDown={(e) => {
                if (e.key === "ArrowDown") {
                  e.preventDefault();
                  setSelected((value) =>
                    movePaletteSelection(value, "next", filtered.length)
                  );
                } else if (e.key === "ArrowUp") {
                  e.preventDefault();
                  setSelected((value) =>
                    movePaletteSelection(value, "previous", filtered.length)
                  );
                } else if (e.key === "Enter") {
                  e.preventDefault();
                  openEntry(filtered[activeIndex]);
                }
              }}
              role="combobox"
              aria-label="Search pages and resources"
              aria-autocomplete="list"
              aria-expanded="true"
              aria-controls="command-palette-results"
              aria-activedescendant={
                activeIndex >= 0
                  ? `command-palette-option-${activeIndex}`
                  : undefined
              }
              placeholder="Search pages, VMs, projects…"
              className="h-11 flex-1 bg-transparent text-sm outline-none placeholder:text-muted-foreground"
            />
          </div>
          {organizations.length > 1 && (
            <label className="flex items-center gap-2 border-b px-4 py-2 text-xs">
              <input
                type="checkbox"
                checked={global}
                disabled={switching}
                onChange={(e) => {
                  setGlobal(e.target.checked);
                  setSelected(0);
                }}
              />
              Search all organizations
            </label>
          )}
          <div className="max-h-72 overflow-y-auto">
            <div
              id="command-palette-results"
              role="listbox"
              aria-label="Search results"
              aria-busy={hierarchySearchFetching}
              className="p-1.5"
            >
              {filtered.length > 0 &&
              filtered.map((entry, i) => {
                const Icon = entry.icon;
                return (
                  <button
                    key={entry.key}
                    disabled={switching}
                    id={`command-palette-option-${i}`}
                    role="option"
                    aria-selected={i === activeIndex}
                    onClick={() => openEntry(entry)}
                    onMouseEnter={() => setSelected(i)}
                    className={cn(
                      "flex w-full items-center gap-2.5 rounded-md px-2.5 py-2 text-left text-[13px]",
                      i === activeIndex && "bg-accent"
                    )}
                  >
                    <Icon className="h-4 w-4 shrink-0 text-muted-foreground" strokeWidth={1.6} />
                    <span className="flex-1 truncate">{entry.label}</span>
                    <span className="text-[10.5px] uppercase tracking-wide text-muted-foreground">
                      {entry.hint}
                    </span>
                  </button>
                );
              })}
              {filtered.length === 0 && !hierarchySearchFetching && !hierarchySearchError && (
                <div className="px-3 py-6 text-center text-sm text-muted-foreground">
                  {normalizedQuery.length > 0 && normalizedQuery.length < 2
                    ? "Type at least 2 characters to search resources."
                    : `No results for “${query}”`}
                </div>
              )}
            </div>
            {searchesResources && hierarchySearchFetching && (
              <div
                role="status"
                className="border-t border-border px-4 py-2 text-xs text-muted-foreground"
              >
                Searching resources…
              </div>
            )}
            {searchesResources && !!hierarchySearch?.failures.length && (
              <div role="alert" className="px-4 py-2 text-xs text-destructive">
                Search failed for {hierarchySearch.failures.join(", ")}.{" "}
                <button className="underline" onClick={() => void retryHierarchySearch()}>
                  Try again
                </button>
              </div>
            )}
            {searchesResources && hierarchySearchError && (
              <div
                role="alert"
                className="flex items-center justify-between gap-3 border-t border-border px-4 py-2 text-xs text-destructive"
              >
                <span>Resource search failed. Page results are still available.</span>
                <button
                  type="button"
                  className="font-medium underline underline-offset-2"
                  onClick={() => void retryHierarchySearch()}
                >
                  Try again
                </button>
              </div>
            )}
          </div>
        </DialogContent>
      </Dialog>
    </>
  );
}
