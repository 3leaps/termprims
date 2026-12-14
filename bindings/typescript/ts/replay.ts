// SPDX-License-Identifier: MIT OR Apache-2.0
import { Machine } from "./machine.js";
import { type StreamOptions, type Token } from "./model.js";
import {
  allTracked,
  updateModes,
  type ModeChange,
  type Modes,
} from "./modes.js";
import { type Keyboard, updateKeyboard, reconcile } from "./keyboard.js";
import {
  reasonFor,
  type DiscardReason,
  type SanitizePolicy,
} from "./projection.js";

export type ReplayPolicy = Pick<
  SanitizePolicy,
  "strip_bidi" | "invalid_utf8_mode"
>;
export type ReplayReason =
  DiscardReason | "suppressed_mode_change" | "suppressed_alternate_screen";
export type RepaintReason =
  | "stale_generation"
  | "no_proven_boundary"
  | "size_mismatch"
  | "history_gap"
  | "alternate_screen"
  | "unsupported_state_change";
export interface State {
  modes: Modes;
  keyboard: Keyboard;
}
export interface Unit {
  token: Token;
  embedded: boolean;
  before: State;
  after: State;
  tracked: boolean;
  activatedAlternate: boolean;
}
export interface Discard {
  start: bigint;
  end: bigint;
  reason: ReplayReason;
}
export interface Handoff {
  emit_bytes: Uint8Array;
  reconciliation_bytes: Uint8Array;
  discarded_range: Discard | null;
  suppressed: boolean;
  repaint_required: boolean;
  repaint_reasons: RepaintReason[];
}

export function copyState(state: State): State {
  const modes = { ...state.modes };
  for (const k of Object.keys(modes) as (keyof Modes)[]) {
    const item = modes[k];
    modes[k] = { ...item, value: { ...item.value } };
  }
  return { modes, keyboard: copyKeyboard(state.keyboard) };
}
function copyKeyboard(keyboard: Keyboard): Keyboard {
  const stack = (s: Keyboard["main_stack"]) =>
    s.status === "known" ? { ...s, entries: [...s.entries] } : { ...s };
  const level = keyboard.modify_other_keys;
  return {
    main_stack: stack(keyboard.main_stack),
    alt_stack: stack(keyboard.alt_stack),
    modify_other_keys: { ...level, value: { ...level.value } },
  };
}

export function alternate(state: State) {
  const value = state.modes.alternate_screen.value;
  return value.status === "known" ? value.enabled : undefined;
}

// Retain immutable state between transitions. Only ESC/CSI can alter it.
// A top-level span owns nested C0s and any same-span secondary diagnostic.
export class UnitScanner {
  readonly machine: Machine;
  boundary: bigint;
  constructor(
    options: StreamOptions,
    public state: State,
    depth: number,
    visit: (unit: Unit) => void,
  ) {
    this.boundary = options.initial_offset ?? 0n;
    this.machine = new Machine(options, (token, embedded) => {
      if ((token.type === "c0" && embedded) || token.range[1] <= this.boundary)
        return;
      const before = this.state;
      let tracked = false,
        activatedAlternate = false;
      if (token.type === "esc" || token.type === "csi") {
        const changes: ModeChange[] = [];
        const modes = { ...before.modes };
        const keyboard = copyKeyboard(before.keyboard);
        const key = updateKeyboard(keyboard, before.modes, token, depth);
        updateModes(modes, token, changes);
        tracked = key || changes.length > 0;
        activatedAlternate = changes.some(
          (c) =>
            c.mode === "alternate_screen" &&
            c.value.status === "known" &&
            c.value.enabled,
        );
        this.state = { modes, keyboard };
      }
      this.boundary = token.range[1];
      visit({
        token,
        embedded,
        before,
        after: this.state,
        tracked,
        activatedAlternate,
      });
    });
  }
}

export function replayReason(
  unit: Unit,
  end: State,
  policy: ReplayPolicy,
): ReplayReason | null {
  const { token: t, embedded, tracked } = unit;
  if (tracked) {
    if (
      t.type === "csi" &&
      t.private_marker === 63 &&
      (t.final_byte === 104 || t.final_byte === 108) &&
      !allTracked(t)
    )
      return "suppressed_control";
    return "suppressed_mode_change";
  }
  let reason: ReplayReason | null = reasonFor(t, embedded, {
    strip_bidi: policy.strip_bidi ?? true,
  });
  if (t.type === "c0" && t.byte === 8) reason = null;
  if (
    !embedded &&
    t.type === "csi" &&
    t.private_marker === null &&
    !t.intermediates_hex &&
    "ABCDEFGHdfsuJKX@PLM".includes(String.fromCharCode(t.final_byte))
  )
    reason = null;
  if (!embedded && t.type === "esc") {
    if (!t.intermediates_hex && (t.final_byte === 55 || t.final_byte === 56))
      reason = null;
    if (
      (t.intermediates_hex === "28" || t.intermediates_hex === "29") &&
      [66, 48, 65].includes(t.final_byte)
    )
      reason = null;
  }
  if (!reason && alternate(unit.before) && alternate(end) === false)
    return "suppressed_alternate_screen";
  return reason;
}

export function filterLiveHandoff(
  unit: Unit,
  raw: Uint8Array | null,
  attach_offset: bigint,
  policy: ReplayPolicy = {},
): Handoff {
  const [start, end] = unit.token.range;
  const result: Handoff = {
    emit_bytes: new Uint8Array(),
    reconciliation_bytes: new Uint8Array(),
    discarded_range: null,
    suppressed: false,
    repaint_required: false,
    repaint_reasons: [],
  };
  if (!raw || BigInt(raw.length) !== end - start) {
    result.suppressed = result.repaint_required = true;
    result.repaint_reasons.push("no_proven_boundary");
    return result;
  }
  const reason =
    start < attach_offset ? replayReason(unit, unit.after, policy) : null;
  if (!reason) {
    result.emit_bytes = new Uint8Array(raw);
    return result;
  }
  result.discarded_range = { start, end, reason };
  result.suppressed = true;
  if (reason === "invalid_utf8" && policy.invalid_utf8_mode !== "omit")
    result.emit_bytes = Uint8Array.of(239, 191, 189);
  if (unit.tracked) {
    const rec = reconcile(unit.before, unit.after);
    result.reconciliation_bytes = rec.bytes;
    if (unit.activatedAlternate)
      result.repaint_reasons.push("alternate_screen");
    if (rec.unsupported || reason === "suppressed_control")
      result.repaint_reasons.push("unsupported_state_change");
  } else if (reason === "suppressed_control")
    result.repaint_reasons.push("unsupported_state_change");
  result.repaint_required = result.repaint_reasons.length > 0;
  return result;
}
