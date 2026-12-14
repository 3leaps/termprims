// SPDX-License-Identifier: MIT OR Apache-2.0

/**
 * Package version synchronized with the repository VERSION file.
 */
export const VERSION = "0.1.0";

/**
 * Default Slice 1 profile identifier.
 */
export const DEFAULT_PROFILE = "unix-pty-xterm-v1";

export * from "./model.js";
export type { Mode, Modes, ModeChange } from "./modes.js";
export type { Query } from "./query.js";
export * from "./stream.js";
export {
  sanitizeBuffer,
  projectPlainText,
  type Projection,
  type SanitizePolicy,
  type DiscardReason,
} from "./projection.js";
export * from "./paste.js";
export * from "./detached.js";
export * from "./inbound.js";
export * from "./titles.js";
export type { Keyboard } from "./keyboard.js";
export {
  filterLiveHandoff,
  type Unit,
  type Handoff,
  type ReplayPolicy,
  type ReplayReason,
} from "./replay.js";
export * from "./session.js";
