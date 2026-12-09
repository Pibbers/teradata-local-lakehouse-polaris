# Known Issues / Open Investigations

Notes from a full reset-and-retest pass (2026-08-18, continued 2026-08-19)
on a WSL2 dev machine. Captures what's blocked, what's still unclear, and
what to check first when picking this back up.

---

## 1. Teradata cannot reach the Docker host over the LAN (WSL2 networking) — BLOCKING

**Symptom:** `CREATE FOREIGN TABLE ... LOCATION ('/s3/<HOST_IP>:9000/raw/')`
hangs indefinitely from BTEQ and has to be killed. Confirmed via a direct
test that Teradata's network path to `<HOST_IP>:9000` never completes —
it isn't a DNS or credentials problem, the TCP connection itself never
establishes.

**Update (2026-08-19):** the Windows host's LAN IP changed (DHCP renewal)
from `192.168.1.231` to `192.168.1.242`; `run_demo.sh`/`reset_demo.sh` were
updated accordingly. Re-verified the root cause against the new IP and it's
unchanged — still blocking:
- `192.168.1.242` confirmed live on the Windows host's Wi-Fi adapter via
  `ipconfig.exe`.
- No `%UserProfile%\.wslconfig` existed, so WSL2 was still in default NAT
  mode (WSL VM at `172.17.164.192`, gateway `vEthernet (WSL)` at
  `172.17.160.1`) — not mirrored networking.
- `netsh interface portproxy show all` returned empty — the fallback
  portproxy/firewall fix was never applied either.
- So a `.wslconfig` with `networkingMode=mirrored` under `[wsl2]` was
  written to `C:\Users\pi255002\.wslconfig` this session (see fix below).
  **It does not take effect until `wsl --shutdown` is run from Windows**
  (not from inside a WSL shell — that would kill the running session) and
  WSL is restarted. Not yet done as of this writing — needs to happen
  before re-testing.

**Root cause (near-certain):** the Docker host in this setup
is WSL2 under Windows. WSL2's default NAT networking only auto-forwards
`localhost` traffic from Windows into the WSL2 VM; it does **not** forward
LAN-wide traffic arriving on the Windows host's real network interface
unless that's explicitly configured. So:
- From *inside* WSL2, `curl localhost:9000` works (proven).
- From *outside* the machine (Teradata, on the LAN), `<HOST_IP>:9000` never
  gets forwarded into WSL2 where the containers actually listen.

**What was ruled out:**
- Not a stale/wrong IP — `192.168.1.242` is live on the Windows host right now
  (re-confirmed 2026-08-19 after the DHCP change).
- Not a Docker/container binding issue — MinIO and Polaris both publish on
  `0.0.0.0`, confirmed via `docker compose ps`.
- Not a credentials or DDL syntax problem — the same statement pattern
  works fine once the network path is reachable (see the WSL-hairpin note
  in item 2, which is a related-but-distinct issue on the *outbound* side).

**Fix in progress:**
- `C:\Users\pi255002\.wslconfig` now has:
  ```
  [wsl2]
  networkingMode=mirrored
  ```
  **Next step (manual, needs Windows, not WSL):** run `wsl --shutdown` from
  an elevated PowerShell/cmd on Windows, then restart WSL. This makes WSL2
  share the Windows host's network directly, which should fix both
  directions (LAN → WSL2 and WSL2 → its own LAN IP) in one shot. Requires
  Windows 11 22H2+.
- Fallback if mirrored mode isn't available or doesn't fully resolve it:
  add `netsh interface portproxy` rules forwarding
  `192.168.1.242:{9000,9001,8181,8182}` to the WSL2 VM's internal IP, plus
  matching Windows Defender Firewall inbound allow rules for those ports.
  Not attempted — this Windows session is not elevated
  (`IsInRole(Administrator)` → `False`), so portproxy/firewall rules
  couldn't be applied from here either.

**Blast radius:** blocks NOS (demos 02–04) and OTF (demos 05–06) equally,
since both depend on Teradata reaching MinIO/Polaris over `HOST_IP`. Demos
00–01 (database/auth object creation, no external storage access) work
fine right now.

**Update (2026-08-19, full retest):** `wsl --shutdown` was run and mirrored
networking is now confirmed active — `hostname -I` inside WSL shows
`192.168.1.242` bound directly to a real interface (`eth4`, on the
`192.168.1.0/24` subnet with the LAN gateway), not the old NAT-only
`172.x` address. **This did not fix the problem.** Re-ran
`CREATE FOREIGN TABLE ... LOCATION ('/s3/192.168.1.242:9000/raw/')` from
BTEQ against live MinIO (confirmed healthy, port published on `0.0.0.0:9000`)
and it hung exactly as before — killed after a 90s timeout.

New diagnostic signal that narrows the cause: a connection attempt from
*inside* WSL to its own mirrored LAN IP (`curl http://192.168.1.242:9000/...`)
fails **instantly** with "Connection refused" — an active RST, meaning the
packet reached the network stack and got a definite answer. Teradata's
attempt to the same `IP:port` from across the LAN instead **hangs with no
response at all**. Instant local refusal vs. silent remote hang is the
signature of a stateful firewall dropping inbound packets, not a routing
problem — routing is now confirmed fine (the IP is directly bound and
locally reachable in principle).

**Conclusion:** mirrored networking fixed the WSL2 topology piece, but the
originally-identified fallback is very likely still needed: Windows
Defender Firewall has no inbound allow rule for 9000/9001/8181/8182, so
external LAN traffic (Teradata) is silently dropped even though the port
is bound and locally-refusable. Still requires an elevated Windows
PowerShell/cmd session to add the firewall rules — not available this
session either.

**Fixed (2026-12-09):** a Windows firewall rule `MinIO 9000 LAN` had been
added at some point, so NOS (port 9000) worked, but OTF step 05 failed with
`Error 7825 ... ICEBERG_IMPORT ... Connect to http://192.168.1.242:8181
failed: Connection timed out` — no rule existed for Polaris. Fixed by
running these from an **elevated** Windows PowerShell (the second rule
covers WSL's mirrored-mode Hyper-V firewall, whose `DefaultInboundAction`
is `Block`; the VMCreatorId is WSL's, from `Get-NetFirewallHyperVVMSetting`):

```powershell
New-NetFirewallRule -DisplayName "Polaris 8181-8182 LAN" -Direction Inbound -Protocol TCP -LocalPort 8181,8182 -Action Allow -Profile Any
New-NetFirewallRule -DisplayName "Silo console 9001 LAN" -Direction Inbound -Protocol TCP -LocalPort 9001 -Action Allow -Profile Any
New-NetFirewallHyperVRule -Name "WSL-Lakehouse-In" -DisplayName "WSL lakehouse ports" -Direction Inbound `
  -VMCreatorId '{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}' -Protocol TCP -LocalPorts 8181,8182,9000,9001 -Action Allow
```

Verified from the Teradata node:
`curl http://192.168.1.242:8181/api/catalog/v1/config` → `401` (reachable;
401 is expected without a token). No portproxy needed with mirrored mode.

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

**Update (2026-08-19):** confirmed this is still broken even with mirrored
networking active (see item 1's update) — `create_iceberg.py` failed with
`curlCode: 7, Could not connect to server; ... 192.168.1.242 port 9000`
while writing table data, despite the script itself using `localhost` for
its own `s3.endpoint` config (it does — see the comment in
`scripts/create_iceberg.py`); Polaris's vended per-table config still wins,
as documented above. Root cause is narrower than "WSL2 NAT vs. mirrored
routing": this Docker install is **Docker Desktop**, which runs containers
inside a separate hidden `docker-desktop` WSL distro and relies on a
Windows-side `localhost`-only relay to forward `127.0.0.1:<port>` into each
attached WSL distro (this is what makes `curl localhost:9000` work from
this distro). That relay does not extend to other addresses — including
this distro's own mirrored LAN IP — so `192.168.1.242:9000` is unreachable
from here regardless of WSL2's networking mode. Mirrored networking was
necessary for item 1 but is not sufficient for this self-hairpin case, and
there's no known WSL-side fix for it (would need Docker Desktop's "host
networking" mode, or the portproxy/firewall fallback that gives Teradata a
route without going through this loopback relay at all).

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

**Update (2026-08-19):** reproduced again on the very next full retest —
`create_iceberg.py` failed with `401 Unauthorized` / `unauthorized_client`
because `.env` still had a `POLARIS_SERVICE_CLIENT_ID`/`SECRET` pair from
an earlier session, while Polaris (whose `polaris-db` Postgres volume had
persisted) had already issued a different pair to the same-named
`pyiceberg_service` principal. Verified directly by requesting an OAuth
token with both credential pairs — the configured one got
`unauthorized_client`, the one from the live `docker compose logs
polaris-setup` output worked. Manually updated `.env` and
`sql/teradata/05_otf_setup.sql`'s `polaris_catalog_auth` to the working
pair (`clientId 8f944c70d19e4a46`) to unblock, exactly as predicted here.
Two occurrences in two sessions — worth implementing the drift-detection
fix below rather than continuing to patch this by hand.

**Fixed (2026-12-09) — credentials half only:** hit a third time after the
MinIO → Silo migration required a fresh `polaris-db` volume
(`unauthorized_client` from `create_iceberg.py`). `polaris-setup.sh` now
calls `POST /api/management/v1/principals/{name}/reset` with the configured
`POLARIS_SERVICE_CLIENT_ID`/`SECRET` on every run. Polaris honours the
supplied pair on reset (verified on the current `apache/polaris:latest`, on
both a fresh volume and a re-run), so `.env` and `05_otf_setup.sql` stay
authoritative and no longer need hand-patching. The **storage endpoint**
half of this issue (immutable `storageConfigInfo.endpoint`) is still open.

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

**Resolved (2026-12-09, TD 20.00.31.105):** the comment was wrong — the
DDL was missing options. With `STORAGE_ENDPOINT('http://<HOST_IP>:9000')`,
`S3_PATH_STYLE_ACCESS('true')` and `S3_SSL_ENABLED('false')` (as the old
Hive-catalog DDL had), `rest_catalog_type('polaris')` reads from local Silo
fine: `COUNT(*)` on `lakehouse_iceberg.demo.sales_events` returned 35000.
Without them, `HELP DATALAKE` works (catalog only) but data-file reads fail
with `Error 6321 OTF Error: null (Service: S3, Status Code: 403 ...)` — the
AWS-style request ID shows Teradata went to real AWS S3, ignoring the
`s3.endpoint` Polaris vends. Header comment in `05_otf_setup.sql` corrected.

---

## 5. `reset_demo.sh` reports "database not found" when it still exists

**New (2026-08-19):** during the full retest, `reset_demo.sh` printed
`DROP DATABASE lakehouse_demo — not found, skipping`, but the very next
`run_demo.sh` run's `00_setup_database.sql` failed with
`*** Failure 5612 A user, database, role, or zone with the specified name
already exists`. The database was never actually dropped — the "not
found" message was wrong. Not yet root-caused (didn't dig into the
detection query in `reset_demo.sh`'s step 1), but it means step 00 can't
be trusted to be idempotent right now. Also noticed a leftover
`sales_events_view` object in `lakehouse_demo` from an earlier session
that isn't in `reset_demo.sh`'s drop list at all (it only drops
`sales_events_nos_out_verify`, `sales_events_nos_out`, `sales_events_td`,
`sales_events_nos`).

**Workaround used this session:** none needed beyond skipping past the
failed step — `01_nos_authorization.sql` and `02_nos_foreign_table.sql`
ran fine against the already-existing database.

---

## 6. OTF write-back engine bug — not investigated

`docs/demo-walkthrough.md`'s Known Limitations already note that
`INSERT INTO lakehouse_iceberg.demo.sales_events` triggers a database
engine bug on TD 20.00.28.81. Not investigated this session — still open
whether this is version-specific, already tracked upstream, or worth
filing.

---

## 7. PyIceberg deflate manifests break Teradata's native OTF reader — FIXED

**Symptom (2026-12-09, TD 20.00.31.105):** in `06_otf_read_validation.sql`,
`COUNT(*)` works but the filtered aggregate (statement 2) fails with
`Error 4952 Native Object Store internal error: Exception while building
manifest file descriptors: Error while decompressing AVRO data`.

**Root cause:** a PyIceberg 0.11.1 bug. `pyiceberg/avro/codecs/deflate.py`
builds raw deflate as `zlib.compress(data)[2:-1]`, which strips 1 of zlib's
4 Adler-32 trailer bytes and leaves 3 bytes of garbage after every Avro block
(confirmed on a real manifest: trailing `a5fc4d` after end of stream).
Python/Java inflaters ignore trailing bytes; Teradata's native reader does not.

**Fix:** `create_iceberg.py` now sets `write.avro.compression-codec = null`
(uncompressed manifests). Rebuilding the table changes snapshot timestamps,
so the time-travel timestamp in `06_otf_read_validation.sql` was updated too
(still hardcoded — see the walkthrough's Known Limitations).

---

## Where to pick this back up

**Status after the 2026-08-19 full retest:** mirrored WSL2 networking is
now active (item 1's original next step is done), but item 1 is still
blocking — `./reset_demo.sh && ./run_demo.sh` was re-run end-to-end and
got through steps 1–4 (Docker health, connectivity checks, TPT, NOS raw
data generation) cleanly, then:
- Step 5 (`create_iceberg.py`, OTF write from the Docker host) failed on
  the item-2 self-hairpin issue.
- Step 6 hit the item-5 stale-database-drop bug on `00_setup_database.sql`
  (harmless — DB already existed), then `02_nos_foreign_table.sql`'s
  `CREATE FOREIGN TABLE` hung and was killed after 90s — same symptom as
  item 1's original report, now with a firewall-drop diagnosis instead of
  a routing one.
- Also re-hit item 3's credential drift live; fixed by updating `.env` and
  `05_otf_setup.sql` to the credentials Polaris actually issued this
  session (`clientId 8f944c70d19e4a46`) — see item 3's update.

1. Resolve item 1 for real: get an elevated Windows PowerShell/cmd session
   and add `netsh interface portproxy` rules forwarding
   `192.168.1.242:{9000,9001,8181,8182}` to WSL2's internal IP, plus
   matching Windows Defender Firewall inbound allow rules for those ports.
   Mirrored networking alone (already done) was not sufficient — the new
   evidence points at the firewall, not routing.
2. Once item 1 is actually fixed, re-run `./reset_demo.sh && ./run_demo.sh`
   end-to-end again. Expect step 5 to *still* fail on item 2 (self-hairpin
   is a separate, Docker-Desktop-architecture issue that portproxy/firewall
   fixes for item 1 won't touch) — that's expected and not a regression.
   Step 6 should get further than this session did.
3. If OTF (05–06) succeeds, item 4 is resolved — remove or correct the
   comment in `05_otf_setup.sql`.
4. If catalog/principal state gets confusing again, consider implementing
   the drift-detection fix from item 3 rather than manually patching
   `.env`/`05_otf_setup.sql` by hand each session — it's now bitten two
   sessions in a row.
5. Look into item 5 (`reset_demo.sh`'s wrong "database not found" message)
   so step 00 is actually idempotent, and add `sales_events_view` to its
   drop list.
