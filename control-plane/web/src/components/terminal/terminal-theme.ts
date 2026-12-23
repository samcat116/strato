import type { ITheme } from "@xterm/xterm";

/**
 * The colors of every xterm console. xterm needs literal values rather than CSS
 * variables, so `background` repeats `--terminal` from `globals.css`: change
 * the two together, or the canvas stands out from the frame around it.
 */
export const TERMINAL_THEME: ITheme = {
  background: "#111827",
  foreground: "#f3f4f6",
  cursor: "#60a5fa",
  cursorAccent: "#1f2937",
  selectionBackground: "#374151",
};
