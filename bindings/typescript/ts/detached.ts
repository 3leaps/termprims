// SPDX-License-Identifier: MIT OR Apache-2.0
import { TerminalError } from "./model.js";

export const DEFAULT_DETACHED_LIMITS = Object.freeze({
  ring_capacity_bytes: 65536,
  max_checkpoints: 256,
  max_resizes: 256,
  max_viewers: 64,
  max_title_bytes: 256,
  max_keyboard_stack_depth: 16,
  max_inbound_paste_bytes: 1048576,
});
export type DetachedLimits = {
  [K in keyof typeof DEFAULT_DETACHED_LIMITS]: number;
};
const ceilings: DetachedLimits = {
  ring_capacity_bytes: 16777216,
  max_checkpoints: 16384,
  max_resizes: 16384,
  max_viewers: 1024,
  max_title_bytes: 4096,
  max_keyboard_stack_depth: 64,
  max_inbound_paste_bytes: 16777216,
};
export function resolveDetachedLimits(
  overrides: Partial<DetachedLimits> = {},
): DetachedLimits {
  const result = { ...DEFAULT_DETACHED_LIMITS, ...overrides };
  for (const k of Object.keys(ceilings) as (keyof DetachedLimits)[]) {
    if (
      !Number.isSafeInteger(result[k]) ||
      result[k] < 1 ||
      result[k] > ceilings[k]
    )
      throw new TerminalError("invalid_limits");
  }
  return result;
}
