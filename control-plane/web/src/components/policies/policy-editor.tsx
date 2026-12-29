"use client";

import { useEffect, useRef, useState } from "react";
import { useRouter } from "next/navigation";
import { Plus } from "lucide-react";
import { toast } from "sonner";

import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { CopyButton } from "@/components/ui/copy-button";
import { DetailPageHeader, DetailPageShell } from "@/components/ui/detail-page-shell";
import { Field } from "@/components/ui/field";
import { InfoTip } from "@/components/ui/info-tip";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { Textarea } from "@/components/ui/textarea";
import { accessPoliciesApi } from "@/lib/api/access-policies";
import { errorMessage } from "@/lib/errors";
import {
  useCreateAccessPolicy,
  useDeleteAccessPolicy,
  useDetachAccessPolicy,
  useUpdateAccessPolicy,
} from "@/lib/hooks";
import { confirmAction } from "@/providers/confirmation-provider";
import type {
  AccessPolicy,
  AccessPolicyEffect,
  AccessPolicyWhoType,
  IAMNodeType,
} from "@/types/api";
import { OptionPicker } from "./option-picker";
import { matchKnown, narrowed, parsePolicyFile, policyFile, type Reference } from "./policy-file";
import {
  createRequest,
  draftOf,
  emptyDraft,
  isNarrowed,
  itemKey,
  labelPrincipal,
  missingPart,
  permissionLabel,
  shortType,
  sourceLabel,
  systemAdminDraft,
  typeLabel,
  unlabeledOf,
  updateRequest,
  type Named,
  type Place,
  type Principal,
  type PolicyDraft,
} from "./policy-model";
import { Chip, EffectBadge, FieldGroup } from "./policy-parts";
import { PlaceLabels } from "./place-labels";
import { PolicySummary } from "./policy-summary";
import { PolicyUse } from "./policy-use";
import {
  useNameOptions,
  usePermissionOptions,
  useUserOptions,
  type NamedOption,
} from "./use-policy-options";

const DAY = 86_400_000;
const LOOKUP_DELAY = 500;

/** The day a moment ends, in the viewer's time zone. Midnight ends the day before. */
function localDay(iso: string): string {
  const date = new Date(new Date(iso).getTime() - 1);
  const pad = (part: number) => String(part).padStart(2, "0");
  return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())}`;
}

/** The last second of a day in the viewer's time zone. */
function endOfDay(day: string): string {
  return new Date(`${day}T23:59:59`).toISOString().replace(/\.\d{3}Z$/, "Z");
}

function useOptions(organizationId: string | undefined, draft: PolicyDraft) {
  const names = useNameOptions(organizationId ?? "");
  const users = useUserOptions(!organizationId);
  const permissions = usePermissionOptions(draft.effect);
  return { ...names, ...(!organizationId && { principals: users }), permissions };
}

/** New values for a draft. The function form builds on the newest draft, for edits that took a while. */
type DraftEdit = Partial<PolicyDraft> | ((current: PolicyDraft) => Partial<PolicyDraft>);

/** Adds and changes policies. The form and the file show the same draft. */
export function PolicyEditor({
  organizationId,
  policy: opened,
  place,
  who,
}: {
  /** None for a policy that makes people system admins. */
  organizationId?: string;
  /** The policy to change, or none to add one. */
  policy?: AccessPolicy;
  /** Where a new policy starts out applying. */
  place?: Place;
  /** Who a new policy starts out being for. */
  who?: Principal;
}) {
  const router = useRouter();
  const create = useCreateAccessPolicy();
  const update = useUpdateAccessPolicy();
  const remove = useDeleteAccessPolicy();
  const detach = useDetachAccessPolicy();
  // The revision that the edits build on. If someone else changed the policy
  // meanwhile, saving says so.
  const [policy] = useState(opened);
  const [initial] = useState(() =>
    policy
      ? draftOf(policy)
      : organizationId
        ? emptyDraft(place && [place], who && [who])
        : systemAdminDraft(who)
  );
  const back = organizationId
    ? { href: "/access/policies", label: "Back to Policies" }
    : { href: "/admin/users", label: "Back to Users" };
  const [draft, setDraft] = useState(initial);
  const [error, setError] = useState<string | null>(null);
  // Only a wish for this save, so it is neither in the draft nor in the file.
  const [locksLabels, setLocksLabels] = useState(true);
  const readOnly = !!policy && !policy.canChange;
  const options = useOptions(organizationId, draft);
  const file = usePolicyFile(organizationId, draft, setDraft, options, policy?.effect);
  /** A form edit wins over the file, which follows it. */
  const edit = (changes: DraftEdit) => {
    file.reset();
    setError(null);
    setDraft((current) => ({
      ...current,
      ...(typeof changes === "function" ? changes(current) : changes),
    }));
  };

  // A policy made from a custom role keeps the role until permissions replace it.
  const keepsRole = !!policy?.customRoleId && draft.permissions.length === 0;
  const missing = keepsRole ? null : missingPart(draft);
  const pending = create.isPending || update.isPending;
  const source = policy && sourceLabel(policy);

  const save = async () => {
    setError(null);
    const locks = locksLabels ? {} : { lockLabelKeys: [] };
    try {
      if (policy) {
        const data = updateRequest(policy, initial, draft);
        if (data) await update.mutateAsync({ id: policy.id, data: { ...data, ...locks } });
        toast.success(`Saved ${draft.name}`);
      } else {
        await create.mutateAsync({ ...createRequest(draft), ...locks });
        toast.success(`Created ${draft.name}`);
      }
      router.push(back.href);
    } catch (failure) {
      setError(errorMessage(failure, "The policy couldn't be saved"));
    }
  };

  const deletePolicy = async () => {
    if (!policy || !(await confirmDelete(policy))) return;
    try {
      await remove.mutateAsync(policy.id);
      toast.success(`Deleted ${policy.name}`);
      router.push(back.href);
    } catch (failure) {
      setError(errorMessage(failure, "The policy couldn't be deleted"));
    }
  };

  const stopFiles = async () => {
    if (!policy || !(await confirmDetach(policy))) return;
    setError(null);
    try {
      await detach.mutateAsync(policy.id);
      toast.success(`${policy.name} no longer comes from files`);
    } catch (failure) {
      setError(errorMessage(failure, "The policy still comes from files"));
    }
  };

  return (
    <DetailPageShell>
      <form
        className="space-y-6"
        onSubmit={(event) => {
          event.preventDefault();
          void save();
        }}
      >
        <DetailPageHeader
          backHref={back.href}
          backLabel={back.label}
          title={policy ? policy.name : organizationId ? "New Policy" : "New System Admin"}
          badge={policy && <EffectBadge effect={policy.effect} />}
          description={
            readOnly
              ? source
                ? `${source}. Change it there.`
                : "You can look at this policy, but not change it."
              : organizationId
                ? "The form and the file are the same policy. Edit either one."
                : "System admins can do everything on this installation, in every organization."
          }
          actions={
            policy?.canDetach ? (
              <Button
                type="button"
                variant="outline"
                disabled={detach.isPending}
                onClick={() => void stopFiles()}
              >
                Stop Managing from Files
              </Button>
            ) : !readOnly && (
              <div className="flex shrink-0 flex-wrap gap-2">
                {policy && (
                  <Button
                    type="button"
                    variant="outline"
                    className="text-destructive"
                    disabled={remove.isPending}
                    onClick={() => void deletePolicy()}
                  >
                    Delete
                  </Button>
                )}
                <Button
                  type="submit"
                  disabled={pending || !draft.name || !!missing || !!file.problem || file.isResolving}
                  title={
                    file.problem ? "Fix the file first" : !draft.name ? "Give it a name first" : (missing ?? undefined)
                  }
                >
                  {policy ? "Save Policy" : "Create Policy"}
                </Button>
              </div>
            )
          }
        />
        {error && (
          <p role="alert" className="text-sm text-destructive">
            {error}
          </p>
        )}
        <div className="grid items-start gap-6 lg:grid-cols-2">
          <Card>
            <CardContent>
              <fieldset disabled={readOnly} className="min-w-0 space-y-6">
                <PolicyFields
                  draft={draft}
                  isNew={!policy}
                  readOnly={readOnly}
                  customRole={keepsRole ? (policy.customRoleName ?? policy.customRoleId) : undefined}
                  hiddenPlaces={policy?.hiddenPlaces ?? 0}
                  forInstallation={!organizationId}
                  organizationId={organizationId}
                  options={options}
                  findName={file.find}
                  onEdit={edit}
                />
              </fieldset>
            </CardContent>
          </Card>
          {organizationId && <div className="min-w-0 space-y-6">
            <Card>
              <CardHeader className="flex flex-row items-center justify-between">
                <CardTitle className="font-mono text-sm">
                  {draft.name || "policy"}.yaml
                </CardTitle>
                <CopyButton value={file.text} label="Copy the file" />
              </CardHeader>
              <CardContent className="space-y-2">
                <Textarea
                  aria-label="Policy file"
                  aria-invalid={!!file.problem}
                  aria-describedby="policy-file-state"
                  value={file.text}
                  readOnly={readOnly}
                  onChange={(event) => file.setText(event.target.value)}
                  spellCheck={false}
                  rows={Math.min(24, Math.max(12, file.text.split("\n").length + 1))}
                  className="dark bg-terminal font-mono text-foreground md:text-xs"
                />
                <p
                  id="policy-file-state"
                  aria-live="polite"
                  className={
                    file.problem ? "text-xs text-destructive" : "text-xs text-muted-foreground"
                  }
                >
                  {file.problem ?? (file.isResolving ? "Looking up names…" : "Comments aren't kept.")}
                </p>
              </CardContent>
            </Card>
            <PolicySummary
              draft={draft}
              replaces={policy?.id}
              locksLabels={locksLabels}
              onLocksLabelsChange={setLocksLabels}
              missing={
                keepsRole
                  ? "A policy with a custom role has no preview."
                  : policy && policy.hiddenPlaces > 0
                    ? "This policy also applies to places you can't see, so there is no preview."
                    : missing
              }
            />
            {policy && (
              <PolicyUse policy={policy} onReduce={readOnly ? undefined : (permissions) => edit({ permissions })} />
            )}
          </div>}
        </div>
      </form>
    </DetailPageShell>
  );
}

function confirmDetach(policy: AccessPolicy): Promise<boolean> {
  return confirmAction({
    title: `Stop managing ${policy.name} from files?`,
    description:
      "It stays as it is, and people can change it here. Remove its file too, or the next apply takes it over again or stops.",
    confirmLabel: "Stop Managing",
  });
}

export function confirmDelete(policy: AccessPolicy): Promise<boolean> {
  return confirmAction(
    policy.effect === "block"
      ? `Delete "${policy.name}"? What it blocks is possible again right away.`
      : `Delete "${policy.name}"? Access that nothing else gives ends right away.`
  );
}

type Options = ReturnType<typeof useOptions>;

/**
 * The text of the file. While somebody types in it, the text is theirs, and the
 * draft follows whenever it makes sense.
 */
function usePolicyFile(
  organizationId: string | undefined,
  draft: PolicyDraft,
  setDraft: (draft: PolicyDraft) => void,
  options: Options,
  /** The effect of a saved policy, which stays as it is. */
  savedEffect?: AccessPolicyEffect
) {
  const [typed, setTyped] = useState<string | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const [isResolving, setResolving] = useState(false);
  /** How many names from the form are being looked up. */
  const [finding, setFinding] = useState(0);
  const latest = useRef(0);
  const timer = useRef<ReturnType<typeof setTimeout>>(undefined);
  useEffect(() => () => clearTimeout(timer.current), []);

  const lookUp = async (who: Reference[], where: Reference[]) => {
    // Names are looked up in one organization.
    if (!organizationId) throw new Error("Nobody has that name. Pick one from the list");
    const text = ({ type, path }: Reference) => `${shortType(type)}/${path}`;
    const found = await accessPoliciesApi.lookUp(organizationId, {
      who: who.map(text),
      where: where.map(text),
    });
    // The server answers with the types that a policy takes.
    return {
      // A label comes with its key, and the form knows it by that.
      who: found.who.map(({ key, value, ...item }) =>
        key === undefined ? (item as Principal) : labelPrincipal({ key, ...(value !== undefined && { value }) })
      ),
      where: found.where as Named<IAMNodeType>[],
    };
  };

  const reset = () => {
    latest.current += 1;
    clearTimeout(timer.current);
    setTyped(null);
    setProblem(null);
    setResolving(false);
  };

  const setText = (text: string) => {
    const turn = ++latest.current;
    clearTimeout(timer.current);
    setTyped(text);
    setResolving(false);
    try {
      const file = parsePolicyFile(text);
      if (savedEffect && file.effect !== savedEffect) {
        const words = savedEffect === "allow" ? "An allow can't become a block" : "A block can't become an allow";
        throw new Error(`${words}. Add a new policy instead`);
      }
      setProblem(null);
      const principals = [
        ...draft.who,
        ...draft.except,
        ...options.principals.map(({ item }) => item),
      ];
      const who = matchKnown(file.who, principals);
      const except = matchKnown(file.except, principals);
      const where = matchKnown(file.where, [
        ...draft.where,
        ...options.places.map(({ item }) => item),
      ]);
      const unknown = [...file.who, ...file.except].filter(
        (_, index) => ![...who, ...except][index]
      );
      const unknownPlaces = file.where.filter((_, index) => !where[index]);
      const accept = (names: Principal[], places: Named<IAMNodeType>[]) => {
        const rest = [...names];
        const restPlaces = [...places];
        setDraft({
          ...file,
          who: who.map((item) => item ?? rest.shift()!),
          except: except.map((item) => item ?? rest.shift()!),
          where: where.map((item, index) => item ?? narrowed(restPlaces.shift()!, file.where[index])),
        });
      };
      if (unknown.length + unknownPlaces.length === 0) {
        accept([], []);
        return;
      }
      setResolving(true);
      timer.current = setTimeout(async () => {
        try {
          const found = await lookUp(unknown, unknownPlaces);
          if (turn !== latest.current) return;
          accept(found.who, found.where);
        } catch (failure) {
          if (turn === latest.current) {
            setProblem(errorMessage(failure, "The names couldn't be looked up"));
          }
        } finally {
          if (turn === latest.current) setResolving(false);
        }
      }, LOOKUP_DELAY);
    } catch (failure) {
      setProblem(errorMessage(failure, "The file can't be read"));
    }
  };

  /** Finds one name that somebody typed into the form. */
  const find = async (field: "who" | "where", text: string) => {
    const slash = text.indexOf("/");
    const reference =
      slash > 0
        ? { type: text.slice(0, slash), path: text.slice(slash + 1) }
        : { type: field === "who" ? "user" : "project", path: text };
    setFinding((count) => count + 1);
    try {
      const found = await lookUp(
        field === "who" ? [reference] : [],
        field === "where" ? [reference] : []
      );
      return found[field][0];
    } finally {
      setFinding((count) => count - 1);
    }
  };

  return {
    text:
      typed ??
      policyFile(
        draft,
        [...options.principals, ...options.places].map(({ item }) => item)
      ),
    problem,
    isResolving: isResolving || finding > 0,
    setText,
    reset,
    find,
  };
}

function PolicyFields({
  draft,
  isNew,
  readOnly,
  customRole,
  hiddenPlaces,
  forInstallation,
  organizationId,
  options,
  findName,
  onEdit,
}: {
  draft: PolicyDraft;
  isNew: boolean;
  readOnly: boolean;
  /** The custom role that decides the permissions, as long as none replace it. */
  customRole?: string;
  hiddenPlaces: number;
  /** Such a policy says who and until when. The rest of it can't be different. */
  forInstallation: boolean;
  organizationId?: string;
  options: Options;
  findName: (field: "who" | "where", text: string) => Promise<Named>;
  onEdit: (changes: DraftEdit) => void;
}) {
  const blocks = draft.effect === "block";
  return (
    <>
      <Field
        id="policy-name"
        label="Name"
        hint="Lowercase letters, digits and hyphens."
      >
        <Input
          id="policy-name"
          value={draft.name}
          maxLength={63}
          required
          autoFocus={isNew}
          onChange={(event) =>
            onEdit({ name: event.target.value.toLowerCase().replace(/[\s_]+/g, "-") })
          }
        />
      </Field>

      {!forInstallation && <FieldGroup label="Permissions">
        {isNew ? (
          <div role="radiogroup" aria-label="Effect" className="flex gap-4 text-sm">
            {(["allow", "block"] as const).map((effect) => (
              <label key={effect} className="flex items-center gap-2">
                <input
                  type="radio"
                  name="policy-effect"
                  checked={draft.effect === effect}
                  onChange={() =>
                    onEdit({
                      effect,
                      // A set that only a block takes has no meaning in an allow.
                      ...(effect === "allow" && {
                        permissions: draft.permissions.filter((item) => !item.endsWith("*")),
                        everyone: false,
                        except: [],
                      }),
                    })
                  }
                  className="size-4 accent-primary"
                />
                {effect === "allow" ? "Allow" : "Block"}
              </label>
            ))}
          </div>
        ) : null}
        {blocks && (
          <p className="text-xs text-muted-foreground">
            Blocks win over everything that allows, for admins too.
          </p>
        )}
        {customRole && (
          <p className="text-sm text-muted-foreground">
            The custom role {customRole} decides. Permissions you add here replace it.
          </p>
        )}
        <ChipList>
          {draft.permissions.map((permission) => (
            <Chip
              key={permission}
              label={permissionLabel(permission)}
              title={permission}
              onRemove={() =>
                onEdit({ permissions: draft.permissions.filter((item) => item !== permission) })
              }
            />
          ))}
        </ChipList>
        {!readOnly && (
          <OptionPicker
            id="policy-permissions"
            label="Add a permission"
            placeholder="Add a permission or a set…"
            options={options.permissions.filter(({ key }) => !draft.permissions.includes(key))}
            onPick={(permission) =>
              onEdit({ permissions: [...draft.permissions, permission] })
            }
          />
        )}
      </FieldGroup>}

      <FieldGroup
        label={
          forInstallation ? (
            "Who"
          ) : (
            <span className="flex items-center gap-1.5">
              Who
              <InfoTip label="Who">
                A label stands for every person and machine in a group that carries it. The labels
                of a VM or sandbox itself don&apos;t count here.
              </InfoTip>
            </span>
          )
        }
      >
        {blocks && (
          <label className="flex items-center gap-2 text-sm">
            <input
              type="checkbox"
              checked={draft.everyone}
              onChange={(event) =>
                onEdit({ everyone: event.target.checked, ...(event.target.checked && { who: [] }) })
              }
              className="size-4 accent-primary"
            />
            Everyone
          </label>
        )}
        {!draft.everyone && (
          <NamedList<AccessPolicyWhoType>
            id="policy-who"
            label="Add who it is for"
            placeholder={forInstallation ? "Add a person…" : "Add a person, group, label or machine…"}
            field="who"
            items={draft.who}
            options={options.principals}
            readOnly={readOnly}
            find={findName}
            onChange={(change) => onEdit((current) => ({ who: change(current.who) }))}
          />
        )}
      </FieldGroup>

      {blocks && (
        <FieldGroup label="Except">
          <NamedList<AccessPolicyWhoType>
            id="policy-except"
            label="Add an exception"
            placeholder="Add an exception…"
            field="who"
            items={draft.except}
            options={options.principals}
            readOnly={readOnly}
            find={findName}
            onChange={(change) => onEdit((current) => ({ except: change(current.except) }))}
          />
        </FieldGroup>
      )}

      {!forInstallation && <FieldGroup
        label={
          <span className="flex items-center gap-1.5">
            Where
            <InfoTip label="Where">
              The policy applies there and to everything inside. Type a name with
              its kind, such as volume/billing/data, for what isn&apos;t listed.
            </InfoTip>
          </span>
        }
      >
        <NamedList<IAMNodeType>
          id="policy-where"
          label="Add where it applies"
          placeholder="Add a project, folder, VM…"
          field="where"
          items={draft.where}
          options={options.places}
          readOnly={readOnly}
          find={findName}
          onChange={(change) => onEdit((current) => ({ where: change(current.where) }))}
          details={(place, change) => (
            <PlaceLabels
              place={place}
              organizationId={organizationId}
              readOnly={readOnly}
              onChange={change}
            />
          )}
        />
        {blocks && draft.where.some(isNarrowed) && (
          <div className="flex flex-wrap items-center gap-2 text-sm">
            <label htmlFor="policy-unlabeled">What lacks the label is</label>
            <NativeSelect
              id="policy-unlabeled"
              className="w-auto"
              value={unlabeledOf(draft) ?? "block"}
              onChange={(event) => onEdit({ unlabeled: event.target.value as AccessPolicyEffect })}
            >
              <option value="block">blocked too</option>
              <option value="allow">not blocked</option>
            </NativeSelect>
          </div>
        )}
        {!blocks && draft.where.some(isNarrowed) && (
          <p className="text-xs text-muted-foreground">
            With a label, the policy gives no permission to create something new.
          </p>
        )}
        {hiddenPlaces > 0 && (
          <p className="text-xs text-muted-foreground">
            It also applies to {hiddenPlaces} {hiddenPlaces === 1 ? "place" : "places"} you
            can&apos;t see.
          </p>
        )}
      </FieldGroup>}

      <UntilField until={draft.until} onChange={(until) => onEdit({ until })} />

      {draft.when === null ? (
        !readOnly && !forInstallation && (
          <Button
            type="button"
            variant="outline"
            size="sm"
            onClick={() => onEdit({ when: "" })}
          >
            <Plus /> Add a Cedar Condition
          </Button>
        )
      ) : (
        <Field
          id="policy-when"
          label="Only when"
          info="A Cedar expression about principal, action, resource and context. Strato checks it on each request."
        >
          <Textarea
            id="policy-when"
            value={draft.when}
            rows={3}
            spellCheck={false}
            placeholder={'resource has environment && resource.environment == "production"'}
            className="font-mono md:text-xs"
            onChange={(event) => onEdit({ when: event.target.value })}
          />
          {!readOnly && (
            <Button type="button" variant="ghost" size="sm" onClick={() => onEdit({ when: null })}>
              Remove Condition
            </Button>
          )}
        </Field>
      )}

      <Field id="policy-description" label="Description">
        <Input
          id="policy-description"
          value={draft.description}
          maxLength={4096}
          onChange={(event) => onEdit({ description: event.target.value })}
        />
      </Field>
    </>
  );
}

function ChipList({ children }: { children: React.ReactNode[] }) {
  if (children.length === 0) return null;
  return <ul className="flex flex-wrap gap-2">{children}</ul>;
}

function NamedList<Type extends string>({
  id,
  label,
  placeholder,
  field,
  items,
  options,
  readOnly,
  find,
  onChange,
  details,
}: {
  id: string;
  label: string;
  placeholder: string;
  field: "who" | "where";
  items: Named<Type>[];
  options: NamedOption<Named<Type>>[];
  readOnly: boolean;
  find: (field: "who" | "where", text: string) => Promise<Named>;
  /** Gets a function because a lookup can end after other edits of the list. */
  onChange: (change: (items: Named<Type>[]) => Named<Type>[]) => void;
  /** What can be changed about each. They come in rows then. */
  details?: (item: Named<Type>, onChange: (item: Named<Type>) => void) => React.ReactNode;
}) {
  const [problem, setProblem] = useState<string | null>(null);
  const same = (a: Named, b: Named) => itemKey(a) === itemKey(b);
  const add = (item: Named<Type>) => {
    setProblem(null);
    onChange((items) => (items.some((other) => same(other, item)) ? items : [...items, item]));
  };
  const replace = (item: Named<Type>, by: Named<Type>) =>
    onChange((items) =>
      items
        .map((other) => (same(other, item) ? by : other))
        .filter((other, index, all) => all.findIndex((first) => same(first, other)) === index)
    );
  const chips = items.map((item, index) => {
    const option = options.find(({ item: { type, id } }) => type === item.type && id === item.id);
    const where = item.project ? ` in ${item.project}` : "";
    const chip = (
      <Chip
        key={itemKey(item)}
        label={option?.label ?? item.name ?? item.id}
        detail={typeLabel(item.type) + where}
        onRemove={() => onChange((items) => items.filter((other) => !same(other, item)))}
      />
    );
    if (!details) return chip;
    // By its place in the list, so that what is open in a row stays open.
    return (
      <li key={index} className="space-y-1">
        <ul>{chip}</ul>
        {details(item, (changed) => replace(item, changed))}
      </li>
    );
  });
  return (
    <>
      {details ? items.length > 0 && <ul className="space-y-3">{chips}</ul> : <ChipList>{chips}</ChipList>}
      {!readOnly && (
        <OptionPicker
          id={id}
          label={label}
          placeholder={placeholder}
          options={options.filter(({ item }) => !items.some((other) => same(other, item)))}
          onPick={(key) => {
            const option = options.find((candidate) => candidate.key === key);
            if (option) add(option.item);
          }}
          textHint="Find"
          onEnterText={(text) => {
            find(field, text).then(
              (found) => add(found as Named<Type>),
              (failure) => setProblem(errorMessage(failure, "The name couldn't be looked up"))
            );
          }}
        />
      )}
      {problem && (
        <p role="alert" className="text-xs text-destructive">
          {problem}
        </p>
      )}
    </>
  );
}

function UntilField({
  until,
  onChange,
}: {
  until: string | null;
  onChange: (until: string | null) => void;
}) {
  const inDays = (days: number) =>
    endOfDay(localDay(new Date(Date.now() + days * DAY).toISOString()));
  return (
    <Field id="policy-until" label="Until">
      <div className="flex flex-wrap items-center gap-2">
        <NativeSelect
          id="policy-until"
          className="w-auto min-w-40"
          value={until ? "date" : "none"}
          onChange={(event) => onChange(event.target.value === "date" ? inDays(30) : null)}
        >
          <option value="none">No end</option>
          <option value="date">Ends after a day</option>
        </NativeSelect>
        {until && (
          <>
            <Input
              type="date"
              aria-label="Last day"
              className="w-auto"
              value={localDay(until)}
              onChange={(event) => event.target.value && onChange(endOfDay(event.target.value))}
            />
            {[1, 7, 30].map((days) => (
              <Button
                key={days}
                type="button"
                variant="outline"
                size="sm"
                onClick={() => onChange(inDays(days))}
              >
                {days === 1 ? "1 day" : `${days} days`}
              </Button>
            ))}
          </>
        )}
      </div>
    </Field>
  );
}

