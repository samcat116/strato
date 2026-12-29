import { parseDocument, stringify } from "yaml";

import {
  longType,
  pathOf,
  shortType,
  type Named,
  type PolicyDraft,
} from "./policy-model";

/** Where the plan and `strato policy apply` look for the same fields. */
const FIELDS = [
  "name",
  "description",
  "allow",
  "block",
  "who",
  "except",
  "where",
  "until",
  "when",
];

/**
 * The file of a policy. The form and the file show the same draft.
 *
 * @param known What else could be meant by a name. Something that shares its name
 * goes by its ID, or the file could not be read back.
 */
export function policyFile(draft: PolicyDraft, known: Named[] = []): string {
  const all = [...draft.who, ...draft.except, ...draft.where, ...known];
  const ids = new Map<string, Set<string>>();
  const key = (item: Named) => `${item.type}/${pathOf(item)}`;
  for (const item of all) ids.set(key(item), (ids.get(key(item)) ?? new Set()).add(item.id));
  const list = (named: Named[]) =>
    named.map((item) => ({
      [shortType(item.type)]: ids.get(key(item))!.size > 1 ? item.id : pathOf(item),
    }));
  const blocks = draft.effect === "block";
  return stringify(
    {
      name: draft.name,
      ...(draft.description && { description: draft.description }),
      [draft.effect]: draft.permissions,
      who: blocks && draft.everyone ? "everyone" : list(draft.who),
      ...(blocks && draft.except.length > 0 && { except: list(draft.except) }),
      where: list(draft.where),
      ...(draft.until && { until: dayOrTime(draft.until) }),
      ...(draft.when != null && { when: draft.when }),
    },
    { lineWidth: 0 }
  );
}

/** Someone or somewhere as a file writes it, before its ID is known. */
export interface Reference {
  type: string;
  path: string;
}

/** A file with names in place of IDs. */
export type ParsedFile = Omit<PolicyDraft, "who" | "except" | "where"> & {
  who: Reference[];
  except: Reference[];
  where: Reference[];
};

class FileProblem extends Error {}

/**
 * Reads a policy file.
 *
 * @throws An error with a sentence for whoever is typing.
 */
export function parsePolicyFile(text: string): ParsedFile {
  const document = parseDocument(text);
  const [error] = document.errors;
  if (error) {
    const line = error.linePos?.[0].line;
    const reason = error.message.split("\n")[0].replace(/ at line \d+.*$/, "");
    throw new FileProblem(line ? `Line ${line}: ${reason}` : reason);
  }
  const file: unknown = document.toJS();
  if (typeof file !== "object" || file === null || Array.isArray(file)) {
    throw new FileProblem("The file must have fields such as name, allow, who and where.");
  }
  const fields = file as Record<string, unknown>;
  const unknown = Object.keys(fields).find((key) => !FIELDS.includes(key));
  if (unknown) throw new FileProblem(`"${unknown}" isn't a field of a policy.`);
  if ("allow" in fields && "block" in fields) {
    throw new FileProblem("A policy allows or blocks. Use a second file for the other.");
  }

  const effect = "block" in fields ? "block" : "allow";
  const everyone = fields.who === "everyone";
  if (everyone && effect === "allow") {
    throw new FileProblem('Only a block can be for "everyone".');
  }
  if (effect === "allow" && fields.except != null) {
    throw new FileProblem('Only a block can have "except".');
  }
  return {
    name: optionalText(fields, "name") ?? "",
    description: optionalText(fields, "description") ?? "",
    effect,
    permissions: permissions(fields[effect], effect),
    everyone,
    who: everyone ? [] : references(fields.who, "who"),
    except: references(fields.except, "except"),
    where: references(fields.where, "where"),
    until: end(optionalText(fields, "until")),
    when: optionalText(fields, "when"),
  };
}

function optionalText(fields: Record<string, unknown>, key: string): string | null {
  const value = fields[key];
  if (value == null) return null;
  // A name such as 2027 is a number to YAML.
  if (typeof value === "string" || typeof value === "number") return String(value);
  throw new FileProblem(`"${key}" must be text.`);
}

function permissions(value: unknown, key: string): string[] {
  const list = value == null ? [] : Array.isArray(value) ? value : [value];
  return list.map((item) => {
    if (typeof item === "string") return item;
    // `- vm: restart` is a field to YAML. People mean `vm:restart`.
    throw new FileProblem(
      `"${key}" takes permissions such as vm:restart, without a space after the colon.`
    );
  });
}

function references(value: unknown, key: string): Reference[] {
  if (value == null) return [];
  const problem = new FileProblem(
    `"${key}" takes a list of names with their type, such as "- project: billing".`
  );
  if (!Array.isArray(value)) throw problem;
  return value.map((item: unknown) => {
    if (typeof item !== "object" || item === null) throw problem;
    const entries = Object.entries(item);
    const [type, path] = entries[0] ?? [];
    if (entries.length !== 1 || (typeof path !== "string" && typeof path !== "number")) {
      throw problem;
    }
    return { type: longType(type), path: String(path) };
  });
}

/** An end at midnight UTC is what a bare day means, so it is written as one. */
function dayOrTime(until: string): string {
  const end = new Date(until).getTime();
  return end % 86_400_000 === 0 ? new Date(end - 1).toISOString().slice(0, 10) : until;
}

/** A day counts in full, in UTC so that it means the same to everyone. */
function end(text: string | null): string | null {
  if (text === null) return null;
  const day = /^\d{4}-\d{2}-\d{2}$/.test(text);
  const date = new Date(day ? `${text}T00:00:00Z` : text);
  if (Number.isNaN(date.getTime())) {
    throw new FileProblem(`"until" must be a day such as 2027-01-31 or a time such as 2027-01-31T18:00:00Z.`);
  }
  if (day) date.setUTCDate(date.getUTCDate() + 1);
  return date.toISOString().replace(/\.\d{3}Z$/, "Z");
}

/**
 * Finds what the references stand for among what the form already knows, so that
 * only new names need a lookup. A name that fits two is left for the server,
 * which says what tells them apart.
 */
export function matchKnown<Type extends string>(
  references: Reference[],
  known: Named<Type>[]
): (Named<Type> | null)[] {
  return references.map(({ type, path }) => {
    const ofType = known.filter((item) => item.type === type);
    const byId = ofType.find(({ id }) => id === path);
    if (byId) return byId;
    const byName = ofType.filter((item) => pathOf(item) === path);
    return byName.every(({ id }) => id === byName[0].id) ? (byName[0] ?? null) : null;
  });
}
