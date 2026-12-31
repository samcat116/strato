import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it } from "vitest";
import { VMIdentityCard } from "./vm-identity-card";
import type { VM } from "@/types/api";

const vm = (daemon: "connected" | "absent", daemonVersion?: string) =>
  ({
    guestIdentityEnabled: true,
    status: "Running",
    spiffeId: "spiffe://strato.local/vm/vm-1",
    instanceIdentityPrincipalId: "identity-1",
    guestIdentityObservation: { daemon, daemonVersion, checkedAt: new Date().toISOString() },
  }) as VM;

describe("identity daemon help", () => {
  afterEach(cleanup);

  it("says how to install a missing daemon again", () => {
    render(<VMIdentityCard vm={vm("absent")} />);
    expect(screen.getByText("Not connected")).toBeInTheDocument();
    expect(screen.getByText(/strato-guest-identity-install\.sh$/)).toBeInTheDocument();
  });

  it("doesn't offer that for a connected one", () => {
    render(<VMIdentityCard vm={vm("connected")} />);
    expect(screen.getByText("Connected")).toBeInTheDocument();
    expect(screen.queryByText(/strato-guest-identity-install/)).not.toBeInTheDocument();
  });

  it("names the version of a connected one", () => {
    render(<VMIdentityCard vm={vm("connected", "0.1.3")} />);
    expect(screen.getByText("Connected (version 0.1.3)")).toBeInTheDocument();
  });
});
