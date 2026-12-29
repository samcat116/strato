"use client";

import { useState } from "react";
import { useRouter } from "next/navigation";
import { KeyRound } from "lucide-react";

import {
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { RowAction } from "@/components/ui/row-action";
import type { AccessPolicyNameType, IAMNodeType } from "@/types/api";
import { PlaceAccess } from "./place-access";

/** The Access tab of something that has a row, but no page of its own. */
export function AccessAction({
  type,
  id,
  name,
}: {
  type: IAMNodeType;
  /** The API leaves it optional. Without one there is nothing to open. */
  id: string | undefined;
  name: string;
}) {
  const [isOpen, setIsOpen] = useState(false);
  if (!id) return null;
  return (
    <>
      <RowAction
        icon={KeyRound}
        label={`Access to ${name}`}
        title="Access"
        onClick={() => setIsOpen(true)}
      />
      <Dialog open={isOpen} onOpenChange={setIsOpen}>
        <DialogContent
          aria-describedby={undefined}
          className="max-h-[85vh] overflow-y-auto sm:max-w-5xl"
        >
          <DialogHeader>
            <DialogTitle>Access to {name}</DialogTitle>
          </DialogHeader>
          <PlaceAccess type={type} id={id} />
        </DialogContent>
      </Dialog>
    </>
  );
}

/** Opens the policies that reach a person or a group. */
export function PoliciesAction({
  type,
  id,
  name,
}: {
  type: AccessPolicyNameType;
  id: string;
  name: string;
}) {
  const router = useRouter();
  return (
    <RowAction
      icon={KeyRound}
      label={`Policies for ${name}`}
      title="Policies"
      onClick={() => router.push(`/access/policies?who=${type}/${id}`)}
    />
  );
}
