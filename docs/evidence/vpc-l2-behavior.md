# Evidence: IBM Cloud VPC L2 behavior: test results

## l2-behaviour-tests
- **Statement:** the results tables for categories 01 to 11.
- **How:** tests between two Ubuntu 22.04 VSIs (`l2ext-l2test-vsi-1`, `l2ext-l2test-vsi-2`, profile cx2-2x4) in subnet 192.168.10.0/24, using tcpdump, ping, and the VPC API for reservations.
- **Where and when:** eu-de-1, 2 April 2026 (the date was in the page's test environment table before this change).
- **Output:** not captured as a run file. The tables on the page are the only record.
- **Not tested:** other regions, profiles or images.
- **Check again:** 30 September 2026 has passed; re-run before relying on it.
