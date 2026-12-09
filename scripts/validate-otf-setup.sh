#!/usr/bin/env bash
# =============================================================
# validate-otf-setup.sh
# Checks whether a Teradata Express v20 node is already configured
# for Open Table Format (OTF) support, or whether the one-time setup
# in docs/setup-td-express-20.md still needs to be applied.
#
# RUN THIS ON THE TDExpress NODE (as root), not on the Docker host.
# It needs `dbscontrol` and `bteq` to be available locally.
#
# It runs the three decisive checks:
#   1. Columnar licensed       (DBS Control flag 245 — top cause of OTF failure)
#   2. OTF functions installed (9 funcs in TD_OTFDB — the install.sh step)
#   3. OTF feature flags        (JavaOTFFlags / DisableMOTF)
#
# Exit code: 0 = OTF ready, 1 = setup doc required, 2 = could not determine.
#
# Usage:
#   ./validate-otf-setup.sh
#   DBC_USER=dbc DBC_PASS=dbc TD_HOST=dbccop1 ./validate-otf-setup.sh
# =============================================================

set -uo pipefail

# ── Config (override via env) ─────────────────────────────────
TD_HOST="${TD_HOST:-dbccop1}"     # local Teradata host alias on the node
DBC_USER="${DBC_USER:-dbc}"
DBC_PASS="${DBC_PASS:-dbc}"

# ── Pretty output helpers ─────────────────────────────────────
if [[ -t 1 ]]; then
  GREEN=$'\033[0;32m'; RED=$'\033[0;31m'; YEL=$'\033[0;33m'; BOLD=$'\033[1m'; RST=$'\033[0m'
else
  GREEN=''; RED=''; YEL=''; BOLD=''; RST=''
fi
pass() { echo "  ${GREEN}PASS${RST}  $1"; }
fail() { echo "  ${RED}FAIL${RST}  $1"; }
warn() { echo "  ${YEL}WARN${RST}  $1"; }

NEED_SETUP=0        # set to 1 by any hard failure
UNDETERMINED=0      # set to 1 if a check could not be run

# ── Preflight: required tools ─────────────────────────────────
if ! command -v dbscontrol >/dev/null 2>&1; then
  echo "${RED}dbscontrol not found.${RST} Run this script on the TDExpress node (as root)." >&2
  exit 2
fi
if ! command -v bteq >/dev/null 2>&1; then
  echo "${RED}bteq not found.${RST} Run this script on the TDExpress node with TTU installed." >&2
  exit 2
fi

echo
echo "${BOLD}Teradata Express — OTF readiness check${RST}"

# ── Version banner (context only, never fails the check) ──────
VER="$(dbscontrol -i 2>/dev/null | grep -iE 'release|version' | head -n1 | sed 's/^[[:space:]]*//')"
[[ -n "$VER" ]] && echo "  node: ${VER}"
echo

# Capture the DBS Control dump once; reuse for all flag checks.
DBSC="$(dbscontrol -i 2>/dev/null)"

# val_of <regex-for-flag-name> -> prints the value after '='
val_of() {
  echo "$DBSC" | grep -iE "$1" | head -n1 | sed -E 's/.*=[[:space:]]*//; s/[[:space:]]+$//'
}

# ── Check 1: Columnar licensed (flag 245) ─────────────────────
echo "${BOLD}1. Columnar licensed (flag 245 — ColumnarPurchased)${RST}"
COL="$(val_of 'ColumnarPurchased')"
if [[ -z "$COL" ]]; then
  warn "ColumnarPurchased not found in dbscontrol output — cannot determine."
  UNDETERMINED=1
elif echo "$COL" | grep -qiE 'true|^1$'; then
  pass "ColumnarPurchased = ${COL}"
else
  fail "ColumnarPurchased = ${COL} (needs TRUE — this is the #1 reason OTF fails on TDExpress)"
  NEED_SETUP=1
fi
echo

# ── Check 2: OTF functions installed (install.sh) ─────────────
echo "${BOLD}2. OTF functions installed (expect 9 in TD_OTFDB)${RST}"
# Sentinel-wrapped count so it is trivial to parse out of BTEQ report output.
BTEQ_OUT="$(bteq <<EOF 2>/dev/null
.LOGON ${TD_HOST}/${DBC_USER},${DBC_PASS}
.SET WIDTH 254
.SET TITLEDASHES OFF
SELECT '###' || TRIM(COUNT(*)) || '###'
FROM DBC.FunctionsV
WHERE DatabaseName = 'TD_OTFDB';
.LOGOFF
.QUIT
EOF
)"
FUNC_COUNT="$(echo "$BTEQ_OUT" | grep -oE '###[0-9]+###' | head -n1 | tr -dc '0-9')"
if echo "$BTEQ_OUT" | grep -qiE 'logon failed|error|rc=|\*\*\* failure'; then
  if [[ -z "$FUNC_COUNT" ]]; then
    warn "Could not query TD_OTFDB (BTEQ logon/query error). Check DBC_USER/DBC_PASS/TD_HOST."
    UNDETERMINED=1
  fi
fi
if [[ -z "$FUNC_COUNT" ]]; then
  [[ "$UNDETERMINED" -eq 0 ]] && { warn "No function count returned — cannot determine."; UNDETERMINED=1; }
elif [[ "$FUNC_COUNT" -ge 9 ]]; then
  pass "TD_OTFDB has ${FUNC_COUNT} functions"
else
  fail "TD_OTFDB has ${FUNC_COUNT} functions (need 9 — run install.sh, Step 1 of the setup doc)"
  NEED_SETUP=1
fi
echo

# ── Check 3: OTF feature flags (732 / 282) ────────────────────
echo "${BOLD}3. OTF feature flags (JavaOTFFlags=0, DisableMOTF=FALSE)${RST}"
JOTF="$(val_of 'JavaOTFFlags')"
MOTF="$(val_of 'DisableMOTF')"

if [[ -z "$JOTF" ]]; then
  warn "JavaOTFFlags not found — cannot determine."
  UNDETERMINED=1
elif [[ "$JOTF" == "0" ]]; then
  pass "JavaOTFFlags = 0 (Iceberg + Delta read/write enabled)"
else
  fail "JavaOTFFlags = ${JOTF} (need 0 — set flag 732)"
  NEED_SETUP=1
fi

if [[ -z "$MOTF" ]]; then
  warn "DisableMOTF not found — cannot determine."
  UNDETERMINED=1
elif echo "$MOTF" | grep -qiE 'false|^0$'; then
  pass "DisableMOTF = ${MOTF} (MOTF active)"
else
  fail "DisableMOTF = ${MOTF} (need FALSE — set flag 282)"
  NEED_SETUP=1
fi
echo

# ── Verdict ───────────────────────────────────────────────────
echo "${BOLD}────────────────────────────────────────────${RST}"
if [[ "$NEED_SETUP" -eq 1 ]]; then
  echo "${RED}${BOLD}OTF NOT ready ❌  — run docs/setup-td-express-20.md${RST}"
  echo "  Apply at least the failed items above (install.sh + flags 245/732/282)."
  echo "  For the Silo/S3 demo also apply the NOS flags (101, 134) and optimizer block."
  exit 1
elif [[ "$UNDETERMINED" -eq 1 ]]; then
  echo "${YEL}${BOLD}OTF status UNDETERMINED ⚠${RST}"
  echo "  One or more checks could not run (see WARN lines). Fix access and re-run."
  echo "  Common cause: wrong DBC_PASS, or not running on the TDExpress node."
  exit 2
else
  echo "${GREEN}${BOLD}OTF ready ✅  — you can skip the setup doc${RST}"
  echo "  NOTE: flag values + known limitations were validated on v20.00.28.81."
  echo "  On a newer build, confirm NOS flags (101/134) if you use Silo/S3 object storage."
  exit 0
fi
