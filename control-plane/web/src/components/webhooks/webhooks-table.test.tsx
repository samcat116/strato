import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";

import type { WebhookSubscription } from "@/types/api";
import { WebhooksTable } from "./webhooks-table";

const webhook = {
  id: "hook",
  name: "ci",
  url: "https://hooks.example.com",
  eventTypes: [],
  isActive: true,
} as unknown as WebhookSubscription;

const renderTable = (canManage: boolean) =>
  render(
    <WebhooksTable
      webhooks={[webhook]}
      isLoading={false}
      canManage={canManage}
      projects={[]}
      onSendTest={vi.fn()}
      onViewDeliveries={vi.fn()}
      onEdit={vi.fn()}
      onRotateSecret={vi.fn()}
      onDelete={vi.fn()}
    />
  );

afterEach(cleanup);

it("offers delivery history, and nothing else, to a reader", () => {
  renderTable(false);
  expect(screen.getAllByRole("button").map((button) => button.getAttribute("aria-label"))).toEqual([
    "View deliveries for ci",
  ]);
});

it("offers every action to a manager", () => {
  renderTable(true);
  expect(screen.getAllByRole("button")).toHaveLength(5);
});
