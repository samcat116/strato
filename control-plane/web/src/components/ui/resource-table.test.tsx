import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it } from "vitest";

import { ResourceTable } from "./resource-table";
import { TableCell, TableRow } from "./table";

const row = (
  <TableRow>
    <TableCell>app-net</TableCell>
  </TableRow>
);

describe("ResourceTable", () => {
  afterEach(cleanup);

  it("names the loading state and shows no rows yet", () => {
    render(
      <ResourceTable
        columns={["Name"]}
        isLoading
        loadingLabel="Loading networks"
        isEmpty
        emptyMessage="No networks found."
      >
        {row}
      </ResourceTable>
    );
    expect(screen.getByRole("status", { name: "Loading networks" })).toBeInTheDocument();
    expect(screen.queryByText("No networks found.")).toBeNull();
    expect(screen.queryByRole("table")).toBeNull();
  });

  it("shows the empty message in place of the table", () => {
    render(
      <ResourceTable columns={["Name"]} isEmpty emptyMessage="No networks found.">
        {null}
      </ResourceTable>
    );
    expect(screen.getByText("No networks found.")).toBeInTheDocument();
    expect(screen.queryByRole("table")).toBeNull();
  });

  it("leaves out false columns, keeps hidden headings named, and adds Actions", () => {
    render(
      <ResourceTable
        columns={[
          { label: "Payload", hidden: true },
          "Name",
          false,
          { label: "VMs", align: "right" },
        ]}
        isEmpty={false}
        emptyMessage=""
      >
        {row}
      </ResourceTable>
    );
    expect(
      screen.getAllByRole("columnheader").map((heading) => heading.textContent)
    ).toEqual(["Payload", "Name", "VMs", "Actions"]);
    expect(screen.getByText("Payload")).toHaveClass("sr-only");
    expect(screen.getByRole("columnheader", { name: "VMs" })).toHaveClass("text-right");
  });

  it("omits the Actions column from a read-only table", () => {
    render(
      <ResourceTable columns={["Name"]} isEmpty={false} emptyMessage="" hasActions={false}>
        {row}
      </ResourceTable>
    );
    expect(screen.queryByRole("columnheader", { name: "Actions" })).toBeNull();
  });
});
