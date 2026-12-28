import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { Field } from "./field";
import { FormDialog } from "./form-dialog";

afterEach(cleanup);

describe("InfoTip", () => {
  function renderField() {
    render(
      <Field id="cpu" label={<span>CPU <span>(optional)</span></span>} info="Counts cores.">
        <input id="cpu" />
      </Field>
    );
    return screen.getByRole("button", { name: "About CPU (optional)" });
  }

  it("keeps the text off the page until it is asked for", () => {
    renderField();
    expect(screen.queryByText("Counts cores.")).toBeNull();
  });

  it("opens on keyboard focus and closes on Escape", () => {
    const icon = renderField();
    act(() => icon.focus());
    expect(screen.getByRole("tooltip")).toHaveTextContent("Counts cores.");
    fireEvent.keyDown(document, { key: "Escape" });
    expect(screen.queryByRole("tooltip")).toBeNull();
  });

  it("opens on a tap, where nothing hovers", () => {
    const icon = renderField();
    fireEvent.pointerDown(icon, { pointerType: "touch" });
    fireEvent.click(icon);
    expect(screen.getByRole("tooltip")).toHaveTextContent("Counts cores.");
  });

  it("isn't there when there is nothing to explain", () => {
    render(
      <Field id="cpu" label="CPU" hint="At least 1.">
        <input id="cpu" />
      </Field>
    );
    expect(screen.queryByRole("button")).toBeNull();
    screen.getByText("At least 1.");
  });
});

describe("a dialog with info icons", () => {
  it("puts the focus on its first field, without showing an explanation", () => {
    render(
      <FormDialog
        open
        onOpenChange={vi.fn()}
        title="Create thing"
        info="What a thing is."
        submitLabel="Create"
        onSubmit={vi.fn()}
        successMessage="Created"
        errorFallback="Failed"
      >
        <Field id="name" label="Name" info="What to call it.">
          <input id="name" />
        </Field>
      </FormDialog>
    );
    expect(screen.getByLabelText("Name")).toHaveFocus();
    expect(screen.queryByRole("tooltip")).toBeNull();
  });
});
