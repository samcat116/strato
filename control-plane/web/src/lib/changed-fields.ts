/**
 * The fields of `current` that differ from `initial`, for an update that leaves
 * everything else as the server has it.
 *
 * `initial` must be what the form opened with, not the latest server value.
 * Otherwise a change someone else made meanwhile looks like the user's own edit
 * and gets reverted.
 */
export function changedFields<T extends object>(
  initial: T,
  current: T
): Partial<T> {
  const changes: Partial<T> = {};
  for (const key of Object.keys(current) as (keyof T)[]) {
    // Values are JSON request fields, so their JSON is their identity.
    if (JSON.stringify(current[key]) !== JSON.stringify(initial[key])) {
      changes[key] = current[key];
    }
  }
  return changes;
}
