import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { EnvironmentField, selectedEnvironment } from "./environment-field";

const web = {
  id: "p-1",
  environments: ["development", "production"],
  defaultEnvironment: "development",
};
const billing = { ...web, id: "p-2" };

afterEach(cleanup);

describe("EnvironmentField", () => {
  it("starts from the project's default and reports a choice", () => {
    const onChange = vi.fn();
    render(
      <EnvironmentField id="env" project={web} value={null} onChange={onChange} />
    );
    const select = screen.getByLabelText<HTMLSelectElement>("Environment");
    expect(select.value).toBe("development");
    fireEvent.change(select, { target: { value: "production" } });
    expect(onChange).toHaveBeenCalledWith({ projectId: "p-1", name: "production" });
  });

  it("drops a choice made for another project with the same environments", () => {
    const choice = { projectId: "p-1", name: "production" };
    expect(selectedEnvironment(web, choice)).toBe("production");
    expect(selectedEnvironment(billing, choice)).toBe("development");
  });
});
