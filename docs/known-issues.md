# Known Issues / Open Investigations

Notes from a full reset-and-retest pass (2026-08-18) on a WSL2 dev machine.
Captures what's blocked, what's still unclear, and what to check first when
picking this back up.

---

## 1. Teradata cannot reach the Docker host over the LAN (WSL2 networking) — BLOCKING

**Symptom:** `CREATE FOREIGN TABLE ... LOCATION ('/s3/<HOST_IP>:9000/raw/')`
hangs indefinitely from BTEQ and has to be killed. Confirmed via a direct
test that Teradata's network path to `<HOST_IP>:9000` never completes —
it isn't a DNS or credentials problem, the TCP connection itself never
establishes.

**Root cause (near-certain, not yet fixed):** the Docker host in this setup
is WSL2 under Windows. `HOST_IP` (`192.168.1.231` at time of writing) is
confirmed to be a real, currently-assigned IP on the Windows host (checked
via `ipconfig.exe`/`Get-NetIPAddress`) — so it's not a stale value. But
WSL2's default NAT networking only auto-forwards `localhost` traffic from
Windows into the WSL2 VM; it does **not** forward LAN-wide traffic arriving
on the Windows host's real network interface unless that's explicitly
configured. So:
- From *inside* WSL2, `curl localhost:9000` works (proven).
- From *outside* the machine (Teradata, on the LAN), `<HOST_IP>:9000` never
  gets forwarded into WSL2 where the containers actually listen.

**What was ruled out:**
- Not a stale/wrong IP — `192.168.1.231` is live on the Windows host right now.
- Not a Docker/container binding issue — MinIO and Polaris both publish on
  `0.0.0.0`, confirmed via `docker compose ps`.
- Not a credentials or DDL syntax problem — the same statement pattern
  works fine once the network path is reachable (see the WSL-hairpin note
  in item 2, which is a related-but-distinct issue on the *outbound* side).

**Likely fix (needs someone with admin on the Windows host to try):**
- Enable **WSL2 mirrored networking mode** (Windows 11 22H2+): add
  `networkingMode=mirrored` under `[wsl2]` in `%UserProfile%\.wslconfig`,
  then `wsl --shutdown` and restart. This makes WSL2 share the Windows
  host's network directly, which should fix both directions (LAN → WSL2
  and WSL2 → its own LAN IP) in one shot.
- Or, without upgrading WSL2 mode: add `netsh interface portproxy` rules
  forwarding `192.168.1.231:{9000,9001,8181,8182}` to the WSL2 VM's
  internal IP, plus matching Windows Defender Firewall inbound allow
  rules for those ports.

**Blast radius:** blocks NOS (demos 02–04) and OTF (demos 05–06) equally,
since both depend on Teradata reaching MinIO/Polaris over `HOST_IP`. Demos
00–01 (database/auth object creation, no external storage access) work
fine right now.

---

## 2. WSL2 can't hairpin to its own LAN IP — FIXED IN CODE, but shapes local testing

Separate from item 1: scripts and health checks that run **on the Docker
host itself** (`run_demo.sh`, `reset_demo.sh`, `generate_data.py`,
`create_iceberg.py`) were using `HOST_IP` to reach their own local MinIO/
Polaris — which is wrong on any host (should be `localhost`) and outright
broken on WSL2, which cannot loop back through the Windows host's own
LAN-facing IP. Fixed in commit `8a2e000`.

Worth knowing when testing locally: even after that fix, `create_iceberg.py`
can still fail, because Polaris's REST catalog **vends its own storage
endpoint** (`storageConfigInfo.endpoint`, sourced from `HOST_IP` at catalog
creation) to every client, including PyIceberg's S3 writer — overriding
whatever `s3.endpoint` the script passes in. On a normal (non-WSL2) Docker
host this is a non-issue, since the host can always reach itself via its
own IP. On this WSL2 machine specifically, it means `create_iceberg.py`
cannot fully succeed until item 1 is resolved, because the catalog's vended
endpoint (correctly set to the real `HOST_IP` for Teradata's sake) is
exactly the address WSL2 can't reach from itself.

---

## 3. Polaris catalog storage config is immutable after creation — worth hardening

`storageConfigInfo.endpoint` on a Polaris catalog can only be set at
creation time — a `PUT /catalogs/{name}` with a changed endpoint is
accepted (200, `entityVersion` bumps) but the endpoint value **silently
does not change**. Confirmed empirically. The only way to update it is to
delete and recreate the catalog (which cascades: drops all namespaces/
tables too).

**Implication:** if `HOST_IP` ever changes (DHCP renewal, different
demo host, network reconfiguration), the catalog silently keeps serving
the old endpoint to every client — including Teradata — with no error
until an actual read/write is attempted. `polaris-setup.sh` doesn't detect
or fix this; it only creates the catalog if missing (409 → skip).

**Suggested fix (not yet implemented):** have `polaris-setup.sh` GET the
existing catalog, compare its `storageConfigInfo.endpoint` against the
currently-computed `MINIO_EXTERNAL_ENDPOINT`, and if they differ, delete
and recreate the catalog (with a clear warning that this drops existing
tables) instead of silently continuing with stale config.

Same drift risk applies to the service principal's credentials — Polaris
sometimes issues its own `clientId`/`clientSecret` rather than honoring
the configured ones (already handled for the *creation* case), but if a
principal already exists with different credentials than what's in `.env`,
`polaris-setup.sh` currently just assumes the configured ones are still
valid, which was observed to be wrong during this session's testing.

---

## 4. `05_otf_setup.sql` claims Polaris+MinIO OTF reads aren't supported — needs clarification

The script's own header comment says:

> MinIO / on-prem S3-compatible → NOT supported via standard DDL ...
> This script is production-correct for AWS S3 deployments. For local
> MinIO + Teradata OTF, use `rest_catalog_type('gravitino')` instead.

This directly contradicts `docs/demo-walkthrough.md`, which documents a
specific past run with real results (7 snapshots, 35,000 rows, working
time travel) using this exact Polaris+MinIO setup. Not yet reconciled —
possibilities:
- The comment is outdated/overly cautious and reads did actually work.
- The documented past results predate some change and are now stale.
- There's a narrower distinction (e.g. only *credential vending* or only
  *writes* are unsupported for non-AWS S3, not reads generally) that the
  comment overstates.

**Next step:** once item 1 is resolved and a full OTF run (05–06) can
actually complete, this will resolve itself empirically. Until then, don't
trust either the comment or the documented past numbers without rerunning.

---

## 5. OTF write-back engine bug — not investigated

`docs/demo-walkthrough.md`'s Known Limitations already note that
`INSERT INTO lakehouse_iceberg.demo.sales_events` triggers a database
engine bug on TD 20.00.28.81. Not investigated this session — still open
whether this is version-specific, already tracked upstream, or worth
filing.

---

## Where to pick this back up

1. Resolve item 1 (WSL2 mirrored networking or portproxy/firewall rules)
   on the Windows host.
2. Re-run `./reset_demo.sh && ./run_demo.sh` end-to-end.
3. If OTF (05–06) succeeds, item 4 is resolved — remove or correct the
   comment in `05_otf_setup.sql`.
4. If catalog/principal state gets confusing again, consider implementing
   the drift-detection fix from item 3 rather than manually deleting and
   recreating the catalog by hand (as was done to unblock this session's
   testing).
