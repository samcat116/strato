"use client";

import { useMemo, useState } from "react";
import { Loader2, Plus, Trash2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { Label } from "@/components/ui/label";
import { confirmAction } from "@/providers/confirmation-provider";
import { Skeleton } from "@/components/ui/skeleton";
import {
  useGroupMembers,
  useOrganizationMembers,
  useAddGroupMembers,
  useRemoveGroupMember,
  groupErrorMessage,
} from "@/lib/hooks";
import { toast } from "sonner";
import type { Group } from "@/types/api";
import { GroupMachines } from "./group-machines";
import { isRemovable, managerNote, sourceNote } from "./group-manager";

interface ManageGroupMembersDialogProps {
  orgId: string;
  group: Group | null;
  open: boolean;
  onOpenChange: (open: boolean) => void;
  /** Whether the current user can add/remove members (org admin). */
  canManage: boolean;
}

export function ManageGroupMembersDialog({
  orgId,
  group,
  open,
  onOpenChange,
  canManage,
}: ManageGroupMembersDialogProps) {
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="bg-card border-border text-foreground">
        {/* Keyed so per-group state (e.g. the pending member selection) resets
            whenever a different group is opened, rather than leaking across
            groups while this component stays mounted. */}
        {group && (
          <MembersManager
            key={group.id}
            orgId={orgId}
            group={group}
            canManage={canManage}
          />
        )}
      </DialogContent>
    </Dialog>
  );
}

function MembersManager({
  orgId,
  group,
  canManage,
}: {
  orgId: string;
  group: Group;
  canManage: boolean;
}) {
  const {
    data: members = [],
    isLoading: isMembersLoading,
    error: membersError,
  } = useGroupMembers(orgId, group.id);
  const {
    data: orgMembers = [],
    isLoading: isOrgMembersLoading,
    error: orgError,
  } = useOrganizationMembers(orgId);
  const addMembers = useAddGroupMembers(orgId, group.id);
  const removeMember = useRemoveGroupMember(orgId, group.id);

  const [adding, setAdding] = useState<string[]>([]);
  const [removing, setRemoving] = useState<string[]>([]);
  const busy = addMembers.isPending || removeMember.isPending;
  const [pendingId, setPendingId] = useState<string | null>(null);

  // Org members who aren't already in the group are the add candidates.
  const candidates = useMemo(() => {
    const memberIds = new Set(members.map((m) => m.id));
    return orgMembers.filter((m) => !memberIds.has(m.id));
  }, [orgMembers, members]);

  // A sync adds everyone itself. Sign-in only adds those who use its provider.
  const canAdd = canManage && !(group.managedBy?.type === "scim" && group.managedBy.active);
  const toReview = members.filter((member) => sourceNote(group, member)).length;

  const selectedAdds = candidates.filter((c) => adding.includes(c.id)).map((c) => c.id);
  const selectedRemovals = members.filter(
    (m) => removing.includes(m.id) && isRemovable(group, m)
  );

  const handleAdd = async () => {
    if (!selectedAdds.length) return;
    try {
      await addMembers.mutateAsync(selectedAdds);
      toast.success(`Added ${selectedAdds.length} to ${group.name}`);
      setAdding([]);
    } catch (error) {
      toast.error(groupErrorMessage(error, "Failed to add members"));
    }
  };

  const removeSelected = async () => {
    const selected = selectedRemovals;
    if (
      !selected.length ||
      !(await confirmAction({
        title: `Remove ${selected.length} from ${group.name}?`,
        description: selected.map((m) => m.email).join(", "),
        confirmLabel: "Remove members",
      }))
    )
      return;
    try {
      await removeMember.mutateAsync(selected.map((m) => m.id));
      setRemoving([]);
      toast.success(`Removed ${selected.length} from ${group.name}`);
    } catch (error) {
      toast.error(groupErrorMessage(error, "Failed to remove members"));
    }
  };

  const handleRemove = async (userId: string, label: string) => {
    setPendingId(userId);
    try {
      await removeMember.mutateAsync(userId);
      setRemoving(removing.filter((id) => id !== userId));
      toast.success(`Removed ${label}`);
    } catch (error) {
      toast.error(groupErrorMessage(error, "Failed to remove member"));
    } finally {
      setPendingId(null);
    }
  };

  return (
    <>
      <DialogHeader>
        <DialogTitle>Manage Members — {group.name}</DialogTitle>
      </DialogHeader>

      <div className="space-y-4 py-2">
        {group.managedBy && (
          <p className="text-sm text-muted-foreground">{managerNote(group.managedBy)}</p>
        )}
        {(membersError || (canAdd && orgError)) && (
          <p role="alert" className="text-sm text-destructive">
            Unable to load the full membership list.
          </p>
        )}
        {canAdd && !orgError && !membersError && (
          <div className="space-y-2">
            <Label>Available people</Label>
            <div className="max-h-40 space-y-2 overflow-y-auto text-sm">
              {!candidates.length &&
                (isOrgMembersLoading || isMembersLoading
                  ? "Loading people…"
                  : "Nobody to add")}
              {candidates.map((c) => (
                <label key={c.id} className="flex items-center gap-2">
                  <input
                    type="checkbox"
                    checked={adding.includes(c.id)}
                    disabled={busy || isMembersLoading}
                    onChange={(e) =>
                      setAdding(
                        e.target.checked ? [...adding, c.id] : adding.filter((id) => id !== c.id)
                      )
                    }
                  />
                  {c.displayName || c.username} ({c.email})
                </label>
              ))}
            </div>
            <Button
              size="sm"
              onClick={handleAdd}
              disabled={!selectedAdds.length || busy || isMembersLoading}
            >
              <Plus /> Add selected ({selectedAdds.length})
            </Button>
          </div>
        )}

        <div className="space-y-2">
          <Label className="text-foreground">
            People{members.length > 0 ? ` (${members.length})` : ""}
          </Label>
          {toReview > 0 && (
            <p className="text-sm text-muted-foreground">
              Your provider didn&apos;t name {toReview === 1 ? "one person" : `${toReview} people`}{" "}
              in this group. Check whether they belong here.
            </p>
          )}
          {isMembersLoading ? (
            <div className="space-y-2">
              {[...Array(2)].map((_, i) => (
                <Skeleton key={i} className="h-11 w-full bg-muted" />
              ))}
            </div>
          ) : members.length === 0 ? (
            <p className="text-sm text-muted-foreground py-4 text-center">
              No people in this group.
            </p>
          ) : (
            <ul className="divide-y divide-border rounded-md border border-border max-h-64 overflow-y-auto">
              {members.map((member) => {
                const label = member.displayName || member.username;
                const isPending = pendingId === member.id;
                const canRemove = canManage && isRemovable(group, member);
                const note = sourceNote(group, member);
                return (
                  <li
                    key={member.id}
                    className="flex items-center justify-between px-3 py-2"
                  >
                    {canRemove && (
                      <input
                        type="checkbox"
                        className="mr-3"
                        disabled={busy}
                        aria-label={`Select ${label} for removal`}
                        checked={removing.includes(member.id)}
                        onChange={(e) =>
                          setRemoving(
                            e.target.checked
                              ? [...removing, member.id]
                              : removing.filter((id) => id !== member.id)
                          )
                        }
                      />
                    )}
                    <div className="flex flex-1 flex-col">
                      <span className="text-sm font-medium text-foreground">
                        {label}
                      </span>
                      <span className="text-xs text-muted-foreground">
                        {member.email}
                      </span>
                      {note && <span className="text-xs text-muted-foreground">{note}</span>}
                    </div>
                    {canRemove && (
                      <Button
                        size="icon-sm"
                        variant="ghost"
                        className="text-muted-foreground hover:text-destructive hover:bg-destructive/10"
                        onClick={() => handleRemove(member.id, label)}
                        disabled={busy}
                        aria-label={`Remove ${label}`}
                      >
                        {isPending ? (
                          <Loader2 className="h-4 w-4 animate-spin" />
                        ) : (
                          <Trash2 className="h-4 w-4" />
                        )}
                      </Button>
                    )}
                  </li>
                );
              })}
            </ul>
          )}
          {canManage && selectedRemovals.length > 0 && (
            <Button size="sm" variant="destructive" disabled={busy} onClick={removeSelected}>
              Remove selected ({selectedRemovals.length})
            </Button>
          )}
        </div>

        {/* Machines can't join a group that a provider fills. */}
        {!group.managedBy && (
          <GroupMachines orgId={orgId} group={group} canManage={canManage} />
        )}
      </div>
    </>
  );
}
