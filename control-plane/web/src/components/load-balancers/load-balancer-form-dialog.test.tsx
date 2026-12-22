import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { loadBalancersApi, type LoadBalancer } from "@/lib/api/platform-services";
import { LoadBalancerFormDialog } from "./load-balancer-form-dialog";

const loadBalancer: LoadBalancer = {
  id: "lb-1",
  name: "web",
  projectId: "project-1",
  logicalNetworkId: "network-1",
  logicalNetworkName: "frontend",
  vip: "10.0.0.2",
  protocol: "tcp",
  healthCheck: {
    enabled: true,
    intervalSeconds: 5,
    timeoutSeconds: 2,
    successThreshold: 1,
    failureThreshold: 3,
  },
  desiredState: "active",
  observedState: "active",
  generation: 1,
  observedGeneration: 1,
  listeners: [],
  backends: [],
};

function renderForm(existing?: LoadBalancer) {
  render(
    <LoadBalancerFormDialog
      loadBalancer={existing}
      projectId="project-1"
      projectName="Production"
      networks={[]}
      onClose={vi.fn()}
      onSaved={vi.fn()}
    />
  );
}

describe("LoadBalancerFormDialog", () => {
  beforeEach(() => {
    vi.spyOn(loadBalancersApi, "update").mockResolvedValue(loadBalancer);
  });
  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it("blocks saving a timeout longer than the interval", () => {
    renderForm(loadBalancer);

    fireEvent.change(screen.getByLabelText("Timeout (seconds)"), {
      target: { value: "6" },
    });

    expect(screen.getByRole("alert").textContent).toContain("timeout");
    expect(
      screen.getByRole<HTMLButtonElement>("button", { name: "Save Changes" })
        .disabled
    ).toBe(true);
  });

  it("keeps the other settings when one of them is edited", async () => {
    renderForm(loadBalancer);

    fireEvent.change(screen.getByLabelText("Protocol"), {
      target: { value: "udp" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));

    await waitFor(() =>
      expect(loadBalancersApi.update).toHaveBeenCalledWith("lb-1", {
        name: "web",
        protocol: "udp",
        healthCheck: loadBalancer.healthCheck,
      })
    );
  });
});
