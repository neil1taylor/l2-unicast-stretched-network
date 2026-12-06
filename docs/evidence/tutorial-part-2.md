# Evidence: Connect and test a stretched L2 network from VMware to VPC (part 2)

## scripts
- **Statement:** steps 7 to 12 run `scripts/build/07` to `11` and `scripts/test/run-all.sh`. The test table lists stages 1 to 8, and stage 9 runs with `--with-migration`.
- **Source:** `scripts/test/run-all.sh` (stage names and order), `scripts/test/09-migration.sh` (the bandwidth figures are printed, not checked) and `scripts/build/08-custom-routes.sh` (route name `l2ext-egress-via-l2vpn`).
- **Not tested:** the commands were not run again for this change. Output blocks come from `tutorial-run-output.md`, whose run date and account were not recorded.

## removed-claims
- **Statement or step:** "Expected bandwidth 200-400 Mbps through the tunnel and 2-5 Gbps inside the VPC".
- **Why not tested:** the figures come from `docs/test-guide.md` ("typical", on the cx2-2x4 profile) with no run file.
- **What would settle it:** run `scripts/test/run-all.sh --with-migration` and save the output.
