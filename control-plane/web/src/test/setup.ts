import "@testing-library/jest-dom/vitest";

// jsdom has no ResizeObserver, which Radix needs to place a tooltip.
globalThis.ResizeObserver ??= class {
  observe() {}
  unobserve() {}
  disconnect() {}
};
