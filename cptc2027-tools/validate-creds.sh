#!/usr/bin/env bash
#
# validate-creds.sh — CPTC credential validation & access mapping
# ---------------------------------------------------------------
# Takes a list of AD credentials (user:pass or user:NTLM-hash pairs) and tests
# EACH PAIR ONCE against an authorized target list, then reports where each
# credential works and whether it grants local admin. Output is report-ready
# CSV + the exact commands run (so your confirmations don't get flagged as
# "commands redacted" again).
#
# DESIGN RULES (why it's built this way):
#   * One credential pair = one login attempt per host. This is validation,
#     NOT password spraying. Never feed this a list of GUESSED passwords.
#   * No default subnet. You MUST supply a targets file = your authorized scope.
#   * Every nxc command is logged verbatim, so you can paste the real command
#     into the report instead of redacting it.
#
# Depends on: netexec (nxc). Optional: a DC in the targets for --pass-pol.
#
# Usage:
#   ./validate-creds.sh -c creds.txt -t targets.txt -d DOMAIN [options]
#
#   -c FILE    credentials file (required). One per line. Accepted formats:
#                  user:password
#                  DOMAIN\user:password
#                  user:aad3b...:31d6cfe0...   (LM:NT hash)
#                  user:31d6cfe0d16ae931b73c59d7e0c089c0  (NT hash only)
#   -t FILE    targets file (required). One IP/host/CIDR per line = your scope.
#   -d NAME    domain (default: WORKGROUP). Overridden by DOMAIN\ in a cred line.
#   -p LIST    protocols to test, comma-separated: smb,winrm,ldap,rdp,mssql
#                  (default: smb — it's the one that reports Pwn3d! for admin)
#   -o DIR     output directory (default: ./validate-YYYYmmdd-HHMMSS)
#   --delay N  seconds to wait between credentials (default: 0)
#   --local    use SMB local auth (--local-auth) instead of domain auth
#   --pass-pol pull the domain password policy from the first target first
#   -y         skip the scope confirmation prompt (for unattended runs)
#   -h         help
#
# EXIT: writes results.csv + per-cred raw logs. Prints a summary table.

set -uo pipefail

# ---- defaults ---------------------------------------------------------------
CREDS=""; TARGETS=""; DOMAIN="WORKGROUP"; PROTOS="smb"
OUTDIR=""; DELAY=0; LOCAL_AUTH=0; PASS_POL=0; ASSUME_YES=0

die() { echo "[!] $*" >&2; exit 1; }

# ---- arg parsing ------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -c) CREDS="${2:-}"; shift 2;;
    -t) TARGETS="${2:-}"; shift 2;;
    -d) DOMAIN="${2:-}"; shift 2;;
    -p) PROTOS="${2:-}"; shift 2;;
    -o) OUTDIR="${2:-}"; shift 2;;
    --delay) DELAY="${2:-}"; shift 2;;
    --local) LOCAL_AUTH=1; shift;;
    --pass-pol) PASS_POL=1; shift;;
    -y) ASSUME_YES=1; shift;;
    -h|--help) grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0;;
    *) die "unknown arg: $1 (use -h)";;
  esac
done

# ---- validation -------------------------------------------------------------
command -v nxc >/dev/null 2>&1 || die "netexec (nxc) not found. Install it first."
[[ -n "$CREDS"   && -f "$CREDS"   ]] || die "credentials file missing/not found (-c)"
[[ -n "$TARGETS" && -f "$TARGETS" ]] || die "targets file missing/not found (-t). This is your authorized scope — it is required."
[[ -z "$OUTDIR" ]] && OUTDIR="./validate-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUTDIR/raw" || die "cannot create output dir"
CSV="$OUTDIR/results.csv"
echo "timestamp,protocol,target,hostname,domain,user,status,admin,detail" > "$CSV"

# Count scope so you know what you're about to touch.
N_CREDS=$(grep -cvE '^\s*(#|$)' "$CREDS")
N_TARGETS=$(grep -cvE '^\s*(#|$)' "$TARGETS")

echo "=============================================================="
echo " CPTC credential validation"
echo "   credentials : $CREDS  ($N_CREDS entries)"
echo "   targets     : $TARGETS  ($N_TARGETS entries)  <-- authorized scope"
echo "   domain      : $DOMAIN   (local-auth: $LOCAL_AUTH)"
echo "   protocols   : $PROTOS"
echo "   output      : $OUTDIR"
echo "=============================================================="
echo "[i] This tests each credential ONCE per host. It is not a sprayer."
echo "[i] Only run against hosts your RoE authorizes."

# ---- scope confirmation (skip with -y) --------------------------------------
if [[ "$ASSUME_YES" -ne 1 ]]; then
  read -r -p "Proceed against the targets above? [y/N] " ans
  [[ "$ans" =~ ^[Yy]$ ]] || die "aborted by user"
fi

# ---- optional: lockout policy first -----------------------------------------
# Knowing the lockout threshold BEFORE testing is the cheap insurance the guide
# (§2B) calls for. Reused passwords across accounts are the realistic risk.
if [[ "$PASS_POL" -eq 1 ]]; then
  FIRST_TGT=$(grep -vE '^\s*(#|$)' "$TARGETS" | head -n1)
  echo "[i] Pulling password policy from $FIRST_TGT ..."
  # Try the first credential so the authenticated policy pull has an identity.
  FIRST_CRED=$(grep -vE '^\s*(#|$)' "$CREDS" | head -n1)
  FU="${FIRST_CRED%%:*}"; FP="${FIRST_CRED#*:}"
  nxc smb "$FIRST_TGT" -d "$DOMAIN" -u "$FU" -p "$FP" --pass-pol \
      2>&1 | tee "$OUTDIR/raw/password-policy.log"
  echo "[i] Review the lockout threshold above before continuing."
  if [[ "$ASSUME_YES" -ne 1 ]]; then
    read -r -p "Continue with validation? [y/N] " ans
    [[ "$ans" =~ ^[Yy]$ ]] || die "aborted after policy review"
  fi
fi

# ---- helper: classify one line of nxc output into CSV ------------------------
# nxc prints, e.g.:
#   SMB  10.0.1.20  445  DC01  [+] LAB\alice:Spring2025 (Pwn3d!)
#   SMB  10.0.1.21  445  WS01  [-] LAB\alice:Spring2025 STATUS_LOGON_FAILURE
parse_line() {
  local proto="$1" line="$2"
  # Only care about lines that carry a login verdict.
  [[ "$line" == *"[+]"* || "$line" == *"[-]"* ]] || return 0
  local ts; ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  # Fields: PROTO  IP  PORT  HOST  [verdict] ...
  local ip host
  ip=$(awk '{print $2}' <<<"$line")
  host=$(awk '{print $4}' <<<"$line")
  local status="fail" admin="no" detail
  if [[ "$line" == *"[+]"* ]]; then
    status="success"
    [[ "$line" == *"(Pwn3d!)"* ]] && admin="yes"
  fi
  # detail = whatever follows the verdict marker, trimmed of commas for CSV sanity
  detail=$(sed -E 's/.*\[[-+]\] //; s/,/;/g' <<<"$line")
  echo "$ts,$proto,$ip,$host,$CUR_DOMAIN,$CUR_USER,$status,$admin,\"$detail\"" >> "$CSV"
}

# ---- main loop: one credential at a time ------------------------------------
idx=0
while IFS= read -r raw; do
  # skip blanks/comments
  [[ -z "$raw" || "$raw" =~ ^[[:space:]]*# ]] && continue
  idx=$((idx+1))

  # --- parse the credential line ---
  CUR_DOMAIN="$DOMAIN"
  userpart="${raw%%:*}"      # everything before first ':'
  secretpart="${raw#*:}"     # everything after first ':'
  # DOMAIN\user form overrides -d
  if [[ "$userpart" == *'\'* ]]; then
    CUR_DOMAIN="${userpart%%\\*}"
    CUR_USER="${userpart##*\\}"
  else
    CUR_USER="$userpart"
  fi

  # --- decide password vs hash ---
  # NT hash = 32 hex chars; LM:NT = 65 chars with a colon.
  AUTHFLAG="-p"; SECRET="$secretpart"
  if [[ "$secretpart" =~ ^[0-9a-fA-F]{32}$ ]]; then
    AUTHFLAG="-H"; SECRET="$secretpart"
  elif [[ "$secretpart" =~ ^[0-9a-fA-F]{32}:[0-9a-fA-F]{32}$ ]]; then
    AUTHFLAG="-H"; SECRET="$secretpart"
  fi

  echo
  echo "[*] ($idx/$N_CREDS) $CUR_DOMAIN\\$CUR_USER"

  IFS=',' read -ra PLIST <<<"$PROTOS"
  for proto in "${PLIST[@]}"; do
    proto=$(echo "$proto" | tr -d '[:space:]')
    [[ -z "$proto" ]] && continue

    # Build the exact command so we can log it verbatim.
    CMD=(nxc "$proto" "$TARGETS" -u "$CUR_USER" "$AUTHFLAG" "$SECRET" --continue-on-success)
    if [[ "$LOCAL_AUTH" -eq 1 && "$proto" == "smb" ]]; then
      CMD+=(--local-auth)
    else
      CMD+=(-d "$CUR_DOMAIN")
    fi

    # Per-cred, per-proto raw log — this is where report commands come from.
    safeuser=$(printf '%s' "$CUR_USER" | tr -c 'A-Za-z0-9._-' '_')
    LOG="$OUTDIR/raw/${proto}_${safeuser}.log"
    {
      echo "# $(date -u +%Y-%m-%dT%H:%M:%SZ)"
      echo "# COMMAND: ${CMD[*]}"
    } >> "$LOG"

    echo "    -> $proto"
    # Run it, show live, capture for parsing.
    while IFS= read -r outline; do
      echo "$outline" | tee -a "$LOG"
      parse_line "$proto" "$outline"
    done < <("${CMD[@]}" 2>&1)
  done

  [[ "$DELAY" -gt 0 ]] && sleep "$DELAY"
done < "$CREDS"

# ---- summary ----------------------------------------------------------------
echo
echo "=============================================================="
echo " SUMMARY"
echo "--------------------------------------------------------------"
succ=$(grep -c ',success,' "$CSV")
adm=$(grep -c ',success,yes,' "$CSV")
echo "  successful logins : $succ"
echo "  local-admin hits  : $adm"
echo
echo "  Admin access (feed these straight into lateral movement):"
grep ',success,yes,' "$CSV" | awk -F',' '{printf "    %-15s %s\\%s\n",$3,$5,$6}' | sort -u
echo "--------------------------------------------------------------"
echo "  CSV      : $CSV"
echo "  Raw logs : $OUTDIR/raw/   (exact commands for the report)"
echo "=============================================================="
