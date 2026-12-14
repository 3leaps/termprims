#!/usr/bin/env node
// SPDX-License-Identifier: MIT OR Apache-2.0

/**
 * Test-only bridge between the language-neutral conformance runner and the
 * browser-safe TypeScript API. Process I/O deliberately lives here, outside
 * the published package.
 */

import {
  Observer,
  assessPaste,
  preparePaste,
  sanitizeBuffer,
  projectPlainText,
} from "../dist/index.js";

function bytesFromHex(hex) {
  const result = new Uint8Array(hex.length / 2);
  for (let index = 0; index < result.length; index += 1) {
    result[index] = Number.parseInt(hex.slice(index * 2, index * 2 + 2), 16);
  }
  return result;
}

function hexFromBytes(bytes) {
  let result = "";
  for (const byte of bytes) result += byte.toString(16).padStart(2, "0");
  return result;
}

function errorObservation(error) {
  if (typeof error?.code !== "string") throw error;
  const result = { code: error.code };
  if (error.code === "offset_overflow") {
    result.current_offset = error.current_offset;
    result.attempted_bytes = error.attempted_bytes;
    result.max_offset = error.max_offset;
  }
  return result;
}

function streamObservation(observer, events, error, includeModes) {
  const result = {
    events,
    offset: observer.offset,
    finished: observer.finished,
  };
  if (error !== undefined) result.error = errorObservation(error);
  if (includeModes) result.modes = observer.modes;
  return result;
}

function runRequest(request) {
  let observer;
  try {
    observer = new Observer({
      initial_offset: BigInt(request.initial_offset),
      limits: request.limits,
      c1_mode: request.c1_mode,
      initial_knowledge: request.initial_knowledge,
    });
  } catch (error) {
    return [{ error: errorObservation(error) }];
  }

  const observations = [];
  for (let index = 0; index < request.ops.length; index += 1) {
    const operation = request.ops[index];
    const includeModes =
      request.observe_modes && index === request.ops.length - 1;
    if (operation.op === "feed") {
      const chunks = operation.chunks_hex ?? [operation.bytes_hex];
      const events = [];
      let failure;
      for (const chunk of chunks) {
        try {
          for (const event of observer.feed(bytesFromHex(chunk)))
            events.push(event);
        } catch (error) {
          failure = error;
          break;
        }
      }
      observations.push(
        streamObservation(observer, events, failure, includeModes),
      );
      continue;
    }
    if (operation.op === "finish") {
      let events = [];
      let failure;
      try {
        events = observer.finish();
      } catch (error) {
        failure = error;
      }
      observations.push(
        streamObservation(observer, events, failure, includeModes),
      );
      continue;
    }
    if (operation.op === "mark_gap") {
      let events = [];
      let failure;
      try {
        events = observer.markGap();
      } catch (error) {
        failure = error;
      }
      observations.push(
        streamObservation(observer, events, failure, includeModes),
      );
      continue;
    }
    if (operation.op === "assess_paste") {
      observations.push(
        assessPaste(
          bytesFromHex(operation.bytes_hex),
          operation.policy,
          operation.observed_mode,
          request.limits,
        ),
      );
      continue;
    }
    if (operation.op === "prepare_paste") {
      observations.push(
        preparePaste(
          bytesFromHex(operation.bytes_hex),
          operation.policy,
          operation.observed_mode,
          operation.confirmation,
          request.limits,
        ),
      );
      continue;
    }
    try {
      const bytes = bytesFromHex(operation.bytes_hex);
      const projection =
        operation.op === "sanitize_buffer"
          ? sanitizeBuffer(bytes, operation.policy, request.limits)
          : projectPlainText(bytes, request.limits);
      observations.push(projection);
    } catch (error) {
      observations.push({ error: errorObservation(error) });
    }
  }
  return observations;
}

async function main() {
  const source = await new Promise((resolve, reject) => {
    let result = "";
    process.stdin.setEncoding("utf8");
    process.stdin.on("data", (chunk) => {
      result += chunk;
    });
    process.stdin.once("end", () => resolve(result));
    process.stdin.once("error", reject);
  });
  const envelope = JSON.parse(source);
  const response = {
    run_id: envelope.run_id,
    observations: runRequest(envelope.request),
  };
  process.stdout.write(
    `${JSON.stringify(response, (_key, value) => {
      if (typeof value === "bigint") return value.toString();
      if (value instanceof Uint8Array) return hexFromBytes(value);
      return value;
    })}\n`,
  );
}

main().catch((error) => {
  process.stderr.write(`${error?.stack ?? error}\n`);
  process.exitCode = 1;
});
