<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# Conformance Discrepancy Record

| Date | Case ID | Contract Rev | Tree | First Differing Field | Controlling Clause | Ruling | Regression |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 2026-12-14 | query-dcs-tab-plus, query-dcs-tab-dollar, query-dcs-del-plus, query-dcs-del-dollar | v1-draft-07 | Rust | DCS event type | DEC-06, QRY-01, PRJ-05 | An embedded C0 or DEL in the header disqualifies the query. Projection discards the enclosing control once. | Cover both intermediates with TAB and DEL during entry and intermediate parsing. |
