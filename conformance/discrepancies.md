<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# Conformance Discrepancy Record

| Date | Case ID | Contract Rev | Tree | First Differing Field | Controlling Clause | Ruling | Regression |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 2026-12-14 | query-dcs-tab-plus, query-dcs-tab-dollar, query-dcs-del-plus, query-dcs-del-dollar | v1-draft-07 | Rust | DCS event type | DEC-06, QRY-01, PRJ-05 | An embedded C0 or DEL in the header disqualifies the query. Projection discards the enclosing control once. | Cover both intermediates with TAB and DEL during entry and intermediate parsing. |
| 2026-12-14 | session-private-* | v2-draft-05 | Rust, TypeScript | Discard reason and repaint | MOD-03, SNP-02, SNP-04 | Only a nonempty list of clean tracked slots qualifies as a tracked change. Otherwise discard the entire control once and request repaint. Apply and reconcile eligible siblings. | Check both the attachment boundary and complete history for sets, resets, omitted values and subparameters. |
| 2026-12-14 | title-prefix-stops-at-* | v2-draft-05 | Rust | Title text bytes | TTL-01 | Truncation stops at the first surviving scalar that exceeds the remaining byte budget. | Follow a wide scalar or a replacement character with ASCII that would fit on its own. |
