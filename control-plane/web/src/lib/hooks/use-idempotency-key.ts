import { useRef } from "react";
import { ApiError } from "@/lib/api/client";

function newIdempotencyKey(): string {
  if (typeof crypto.randomUUID === "function") {
    try {
      return crypto.randomUUID();
    } catch {
      // Some browsers expose the method on plaintext origins but reject the
      // call. Fall through to the Web Crypto primitive allowed there.
    }
  }

  // `randomUUID` is secure-context-only, but `getRandomValues` remains
  // available on Strato's supported plaintext HTTP deployments. Build an
  // RFC 4122 version-4 UUID from those random bytes there.
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0"));
  return [
    hex.slice(0, 4).join(""),
    hex.slice(4, 6).join(""),
    hex.slice(6, 8).join(""),
    hex.slice(8, 10).join(""),
    hex.slice(10).join(""),
  ].join("-");
}

/**
 * Sends a request with an `Idempotency-Key`, so that the server does the work
 * once however often the same request arrives.
 *
 * `intentKey` is a stable fingerprint of the HTTP method, target, and body.
 * The same intent keeps its key while a request is in flight (a double click)
 * and after a failure that leaves the outcome open (a retry).
 */
export function useIdempotencyKey() {
  const openAttempt = useRef<{ intentKey: string; idempotencyKey: string } | null>(null);

  return async function withKey<Result>(
    intentKey: string,
    request: (idempotencyKey: string) => Promise<Result>
  ): Promise<Result> {
    const attempt =
      openAttempt.current?.intentKey === intentKey
        ? openAttempt.current
        : { intentKey, idempotencyKey: newIdempotencyKey() };
    openAttempt.current = attempt;
    const settle = () => {
      if (openAttempt.current === attempt) openAttempt.current = null;
    };
    try {
      const result = await request(attempt.idempotencyKey);
      // A decoded response is definitive. The next submission is a new
      // intent even if its fields happen to be identical.
      settle();
      return result;
    } catch (error) {
      // A 4xx response definitively rejected this delivery, so another
      // submission is a new attempt. Transport failures and 5xx responses
      // are ambiguous: a gateway may have lost the upstream response, and
      // the control plane can fail while recording a committed response.
      if (error instanceof ApiError && error.status < 500) settle();
      throw error;
    }
  };
}
