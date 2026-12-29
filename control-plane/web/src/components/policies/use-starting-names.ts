import type { AccessPolicyNameType, IAMNodeType } from "@/types/api";
import type { Named, Place, Principal } from "./policy-model";
import { useNameOptions, type NamedOption } from "./use-policy-options";

function named<Type extends string>(
  reference: string | null,
  options: NamedOption<Named<Type>>[]
): { item?: Named<Type>; isUnknown: boolean } {
  const [type, id] = reference?.split("/") ?? [];
  if (!type || !id) return { isUnknown: false };
  const known = options.find(({ item }) => item.type === type && item.id === id);
  return { item: known?.item ?? { type: type as Type, id }, isUnknown: !known };
}

/** What `type/ID` in the address stands for, with names once they are known. */
export function useStartingNames(
  organizationId: string,
  references: { where: string | null; who: string | null }
): { place?: Place; who?: Principal; isLoading: boolean } {
  const { places, principals, isLoading } = useNameOptions(organizationId);
  const place = named<IAMNodeType>(references.where, places);
  const who = named<AccessPolicyNameType>(references.who, principals);
  return {
    place: place.item,
    who: who.item,
    isLoading: isLoading && (place.isUnknown || who.isUnknown),
  };
}
