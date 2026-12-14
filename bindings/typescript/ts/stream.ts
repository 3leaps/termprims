// SPDX-License-Identifier: MIT OR Apache-2.0
import { Machine } from "./machine.js";
import type { StreamOptions, Token } from "./model.js";
import {
  initialModes,
  updateModes,
  type Modes,
  type ModeChange,
} from "./modes.js";
import { classify, type Query } from "./query.js";

export type StreamEvent = Token | Query | ModeChange;

/** Raw terminal tokens, without query substitution or mode changes. */
export class Decoder {
  private readonly machine: Machine;
  private events: Token[] = [];
  constructor(options: StreamOptions = {}) {
    this.machine = new Machine(options, (token) => this.events.push(token));
  }
  get offset() {
    return this.machine.offset;
  }
  get finished() {
    return this.machine.finished;
  }
  feed(chunk: Uint8Array) {
    this.machine.feed(chunk);
    return this.take();
  }
  finish() {
    this.machine.finish();
    return this.take();
  }
  private take() {
    const events = this.events;
    this.events = [];
    return events;
  }
}

/** Live observation. Query events describe requests and never generate replies. */
export class Observer {
  private readonly machine: Machine;
  private events: StreamEvent[] = [];
  private state: Modes;
  constructor(options: StreamOptions = {}) {
    this.state = initialModes(options.initial_knowledge === "FreshTerminal");
    this.machine = new Machine(options, (token, embedded) => {
      if (
        token.type === "csi" ||
        token.type === "osc" ||
        token.type === "dcs"
      ) {
        const query = classify(token, embedded);
        if (query) {
          this.events.push(query);
          return;
        }
      }
      this.events.push(token);
      if (token.type === "csi" || token.type === "esc")
        updateModes(this.state, token, this.events);
    });
  }
  get offset() {
    return this.machine.offset;
  }
  get finished() {
    return this.machine.finished;
  }
  get modes(): Modes {
    const snapshot = {} as Modes;
    for (const key of Object.keys(this.state) as (keyof Modes)[]) {
      const { value, source_offset } = this.state[key];
      snapshot[key] = { value: { ...value }, source_offset };
    }
    return snapshot;
  }
  markGap(): StreamEvent[] {
    this.machine.gap();
    this.state = initialModes(false, this.offset);
    return [];
  }
  feed(chunk: Uint8Array) {
    this.machine.feed(chunk);
    return this.take();
  }
  finish() {
    this.machine.finish();
    return this.take();
  }
  private take() {
    const events = this.events;
    this.events = [];
    return events;
  }
}
