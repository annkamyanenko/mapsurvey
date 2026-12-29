# Live mandatory-answer validation

Date: 2026-12-29

One isolated synthetic anonymous session on the newly published test version exercised the private HTTPS entry, the general form, map and final submission. The server rejected a missing general field and persisted no rejected selections; it rejected a map without a point, a missing child field, whitespace-only text and an empty multiselect. The rejected map attempts persisted zero points. The completed valid test was independently confirmed in the database: version 2, completed, required criteria satisfied, 22 answer rows (7 general fields, 1 point, 14 linked child fields). The synthetic test record is explicitly marked for exclusion from research data.

An earlier version's historical test records were archived intact when the new questionnaire version was published. Deployment retained a private backup, validated the application and served static assets behind the unchanged private gateway.

External accessibility diagnostics localized one reported VPN path failure to the TCP handshake, before HTTPS or questionnaire code executes. SYN packets reached the guest, which emitted SYN-ACK replies, but the final ACK was not observed. Local/provider firewall rules were absent and other external paths had successfully reached the endpoint. The exact upstream loss point has not been determined. No participant traffic content or private IP addresses are included in this repository. No network configuration changes were made as part of this test.
