// SPDX-License-Identifier: MIT OR Apache-2.0
import type { Csi, Esc, Range, TriState } from "./model.js";

const mouse = [
  "mouse_x10_normal",
  "mouse_button_event",
  "mouse_any_event",
] as const;
const order = [
  "bracketed_paste",
  "alternate_screen",
  "cursor_visible",
  "focus_reporting",
  "sync_output",
  ...mouse,
  "mouse_sgr",
] as const;
export type Mode = (typeof order)[number];
export type Modes = Record<
  Mode,
  { value: TriState; source_offset: bigint | null }
>;
export interface ModeChange {
  type: "mode_change";
  mode: Mode;
  range: Range;
  previous: TriState;
  value: TriState;
  source: "reset" | "dec_private";
}
const parameters: Partial<Record<number, Mode>> = {
  2004: "bracketed_paste",
  1049: "alternate_screen",
  1047: "alternate_screen",
  47: "alternate_screen",
  25: "cursor_visible",
  1004: "focus_reporting",
  2026: "sync_output",
  1000: mouse[0],
  1002: mouse[1],
  1003: mouse[2],
  1006: "mouse_sgr",
};

/** Replay requires the whole DECSET/DECRST to be understood, even though
 * the observer applies each eligible parameter independently. */
export function allTracked(event: Csi): boolean {
  return (
    event.params.length > 0 &&
    event.params.every(
      ({ value, subparams }) =>
        value !== null &&
        subparams.length === 0 &&
        parameters[value] !== undefined,
    )
  );
}

export function initialModes(
  fresh: boolean,
  source_offset: bigint | null = null,
): Modes {
  const modes = {} as Modes;
  for (const mode of order) {
    modes[mode] = {
      value: fresh
        ? { status: "known", enabled: mode === "cursor_visible" }
        : { status: "unknown" },
      source_offset,
    };
  }
  return modes;
}
export function updateModes(
  modes: Modes,
  event: Csi | Esc,
  out: { push(change: ModeChange): void },
) {
  if (event.had_embedded_c0_or_del) return;
  const { range, intermediates_hex: mid, final_byte: final } = event;
  function set(mode: Mode, enabled: boolean, source: ModeChange["source"]) {
    const previous = modes[mode].value;
    const value: TriState = { status: "known", enabled };
    modes[mode] = { value, source_offset: range[0] };
    if (
      source === "dec_private" ||
      previous.status === "unknown" ||
      previous.enabled !== enabled
    ) {
      out.push({
        type: "mode_change",
        range: [...range],
        mode,
        previous: { ...previous },
        value: { ...value },
        source,
      });
    }
  }
  if (event.type === "esc") {
    if (mid === "" && final === 0x63)
      for (const mode of order) set(mode, mode === "cursor_visible", "reset");
    return;
  }
  if (
    mid === "21" &&
    final === 0x70 &&
    event.private_marker === null &&
    !event.params.length
  ) {
    for (const mode of order.slice(2))
      set(mode, mode === "cursor_visible", "reset");
    return;
  }
  if (
    mid !== "" ||
    event.private_marker !== 0x3f ||
    (final !== 0x68 && final !== 0x6c)
  )
    return;
  const enable = final === 0x68;
  for (const { value, subparams } of event.params) {
    if (value === null || subparams.length) continue;
    const mode = parameters[value];
    if (!mode) continue;
    set(mode, enable, "dec_private");
    if (enable && mouse.some((m) => m === mode)) {
      for (const other of mouse) {
        const current = modes[other].value;
        if (other !== mode && (current.status === "unknown" || current.enabled))
          set(other, false, "dec_private");
      }
    }
  }
}
