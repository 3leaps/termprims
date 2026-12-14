// SPDX-License-Identifier: MIT OR Apache-2.0
export function utf8Width(lead: number): number {
  if (lead < 128) return 1;
  if (lead < 0xc2 || lead > 0xf4) return 0;
  return lead < 0xe0 ? 2 : lead < 0xf0 ? 3 : 4;
}

export function validContinuation(
  lead: number,
  index: number,
  byte: number,
): boolean {
  if (byte < 0x80 || byte > 0xbf) return false;
  if (index !== 1) return true;
  switch (lead) {
    case 0xe0:
      return byte >= 0xa0;
    case 0xed:
      return byte <= 0x9f;
    case 0xf0:
      return byte >= 0x90;
    case 0xf4:
      return byte <= 0x8f;
    default:
      return true;
  }
}

export function scalarAt(
  bytes: Uint8Array,
  start: number,
): { width: number; codepoint: number } | null {
  const lead = bytes[start];
  if (lead === undefined) return null;
  const width = utf8Width(lead);
  if (width < 2 || start + width > bytes.length) return null;
  for (let index = 1; index < width; index += 1) {
    const next = bytes[start + index];
    if (next === undefined || !validContinuation(lead, index, next))
      return null;
  }
  let codepoint = lead & ((1 << (8 - width - 1)) - 1);
  for (let index = 1; index < width; index += 1)
    codepoint = (codepoint << 6) | (bytes[start + index]! & 63);
  return { width, codepoint };
}

export function invalidSubpartLength(bytes: Uint8Array, start: number): number {
  const lead = bytes[start];
  if (lead === undefined || lead < 0xc2 || lead > 0xf4) return 1;
  const width = utf8Width(lead);
  let length = 1;
  for (
    let index = 1;
    index < width && start + index < bytes.length;
    index += 1
  ) {
    const next = bytes[start + index];
    if (next === undefined || !validContinuation(lead, index, next)) break;
    length += 1;
  }
  return length;
}

export function isBidiOverride(codepoint: number): boolean {
  return (
    (codepoint >= 0x202a && codepoint <= 0x202e) ||
    (codepoint >= 0x2066 && codepoint <= 0x2069) ||
    codepoint === 0x200e ||
    codepoint === 0x200f ||
    codepoint === 0x061c
  );
}
