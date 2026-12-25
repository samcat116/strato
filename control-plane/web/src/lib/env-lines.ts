/**
 * Parses `KEY=VALUE` lines into an env map. Blank lines are ignored; the value
 * keeps everything after the first `=` (so `FOO=a=b` yields `a=b`).
 */
export function parseEnv(value: string): Record<string, string> {
  const env: Record<string, string> = {};
  for (const line of value.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    const eq = trimmed.indexOf("=");
    if (eq <= 0) continue;
    env[trimmed.slice(0, eq).trim()] = trimmed.slice(eq + 1);
  }
  return env;
}
