#!/usr/bin/env bash
#
# setup-engagement.sh — CPTC evidence + "good screenshot" environment setup
# -------------------------------------------------------------------------
# Builds a clean engagement workspace and an evidence-capture environment so
# your confirmations are easy to follow and never "command-redacted" again.
#
# It directly answers the regionals feedback:
#   * "commands redacted / confirmations hard to follow"  -> full timestamped
#     command logs via script+ts, and a prompt that shows the command in-frame.
#   * "need more replication detail"                       -> notes helper that
#     timestamps every step you record while you work.
#   * "scope has no exclusions / RoE"                      -> RoE + scope
#     templates created up front so you fill them in on day one.
#   * debrief: asciinema, flameshot, finish the report DURING the test.
#
# After running it once, start each working shell with:
#     source ~/engagements/<name>/env.sh
# then use:  shot <tag> | rec <tag> | logsh <tag> | note "<text>"
#
# Usage:
#   ./setup-engagement.sh [-n NAME] [-b BASEDIR] [-o "Your Name"]
#     -n NAME     engagement name (default: cptc-globals)
#     -b BASEDIR  base directory (default: ~/engagements)
#     -o NAME     operator name, shown on the screenshot banner
#     -h          help

set -uo pipefail

NAME="cptc-globals"
BASE="$HOME/engagements"
OPERATOR="${USER:-operator}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n) NAME="${2:-}"; shift 2;;
    -b) BASE="${2:-}"; shift 2;;
    -o) OPERATOR="${2:-}"; shift 2;;
    -h|--help) grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0;;
    *) echo "[!] unknown arg: $1 (use -h)" >&2; exit 1;;
  esac
done

ROOT="$BASE/$NAME"
echo "[*] Creating engagement workspace at: $ROOT"

# ---- directory layout -------------------------------------------------------
# One obvious home for every artifact type. Per-finding evidence folders keep
# screenshots/logs tied to the finding they prove (fixes H1/H2 "same proof").
umask 077   # loot and creds stay readable only by you (guide intro does this)
for d in scope loot evidence screenshots recordings reports scripts findings; do
  mkdir -p "$ROOT/$d"
done

# ---- scope / RoE templates (fill these in on day one) -----------------------
if [[ ! -f "$ROOT/scope/targets.txt" ]]; then
cat > "$ROOT/scope/targets.txt" <<'EOF'
# Authorized in-scope hosts / subnets — ONE per line.
# This file is what validate-creds.sh and your scans read. If it's not here,
# it's not in scope. Keep it current.
# 10.0.1.0/24
EOF
fi

if [[ ! -f "$ROOT/scope/exclusions.txt" ]]; then
cat > "$ROOT/scope/exclusions.txt" <<'EOF'
# Explicitly OUT OF SCOPE (hosts, services, actions). Regionals feedback flagged
# that the report had no exclusions. Write them down and honor them.
EOF
fi

if [[ ! -f "$ROOT/scope/roe.md" ]]; then
cat > "$ROOT/scope/roe.md" <<'EOF'
# Rules of Engagement

- Engagement window:
- In-scope subnets (see scope/targets.txt):
- Exclusions (see scope/exclusions.txt):
- **Destructive / high-risk actions requiring client approval FIRST:**
  (e.g. Zerologon / machine-account reset, service binary replacement,
   DCSync, anything that changes production state.)
  Regionals lesson: Zerologon was run on the production DC without approval and
  the secure channel restoration wasn't documented. Get approval, and if you
  do reset a machine account, record restoring the secure channel.
- Client contact + method for approvals:
- Report generator export location:
EOF
fi

# ---- the sourceable evidence environment ------------------------------------
# This is what makes screenshots readable and commands un-redactable.
cat > "$ROOT/env.sh" <<EOF
# Source me at the start of every working shell:
#   source "$ROOT/env.sh"
export ENG_ROOT="$ROOT"
export ENG_NAME="$NAME"
export ENG_OPERATOR="$OPERATOR"

# Screenshot-friendly prompt: timestamp + operator@host + cwd on its own line,
# so every screenshot carries its own context (who/when/where) in-frame.
export PROMPT_COMMAND=''
export PS1='\[\e[1;32m\]\$(date -u +%H:%M:%SZ) \[\e[1;36m\]'"\$ENG_OPERATOR"'@\h\[\e[0m\] \[\e[1;33m\]\w\[\e[0m\]\n\\\$ '

banner() {
  echo "=================================================================="
  echo " CPTC :: \$ENG_NAME :: operator \$ENG_OPERATOR :: \$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "=================================================================="
}

# shot <tag> : capture a screenshot into the engagement, named + timestamped.
# Uses flameshot if present (region select), falls back to scrot (full screen).
shot() {
  local tag="\${1:-shot}"; local ts; ts=\$(date -u +%Y%m%d-%H%M%SZ)
  local out="\$ENG_ROOT/screenshots/\${ts}_\${tag}.png"
  if command -v flameshot >/dev/null 2>&1; then
    flameshot gui -p "\$out"
  elif command -v scrot >/dev/null 2>&1; then
    scrot "\$out"
  else
    echo "[!] install flameshot or scrot for screenshots"; return 1
  fi
  echo "[+] saved \$out"
}

# rec <tag> : record the terminal with asciinema (replayable proof of steps).
rec() {
  local tag="\${1:-session}"; local ts; ts=\$(date -u +%Y%m%d-%H%M%SZ)
  local out="\$ENG_ROOT/recordings/\${ts}_\${tag}.cast"
  command -v asciinema >/dev/null 2>&1 || { echo "[!] install asciinema"; return 1; }
  echo "[+] recording -> \$out  (type 'exit' to stop)"
  asciinema rec "\$out"
}

# logsh <tag> : start a logged subshell. Every command + output is saved with
# per-line UTC timestamps, so you can paste the EXACT command into the report
# instead of redacting it. 'ts' comes from the moreutils package.
logsh() {
  local tag="\${1:-shell}"; local ts; ts=\$(date -u +%Y%m%d-%H%M%SZ)
  local out="\$ENG_ROOT/evidence/\${ts}_\${tag}.log"
  if command -v ts >/dev/null 2>&1; then
    echo "[+] logging shell -> \$out  (type 'exit' to stop)"
    script -q -f -c "\$SHELL" >(ts '%Y-%m-%dT%H:%M:%SZ' > "\$out")
  else
    echo "[+] logging shell -> \$out  (install moreutils for timestamps)"
    script -q -f "\$out" -c "\$SHELL"
  fi
}

# note "<text>" : append a timestamped line to the running notes file. Use it
# constantly — it becomes your replication steps and report raw material.
note() {
  local f="\$ENG_ROOT/reports/notes.md"
  echo "- \$(date -u +%Y-%m-%dT%H:%M:%SZ)  \$*" >> "\$f"
  echo "[+] noted"
}

# finding <ID> : make a per-finding folder so each finding's proof is isolated
# (fixes the "H1 and H2 share the same proof" feedback).
finding() {
  local id="\${1:?usage: finding <ID>}"
  mkdir -p "\$ENG_ROOT/findings/\$id"/{screenshots,commands}
  echo "[+] \$ENG_ROOT/findings/\$id"
}

banner
echo "[i] helpers: shot <tag> | rec <tag> | logsh <tag> | note \"...\" | finding <ID>"
EOF

# ---- dependency check (don't fail, just report) -----------------------------
echo "[*] Checking evidence tools:"
for t in flameshot scrot asciinema script ts; do
  if command -v "$t" >/dev/null 2>&1; then
    echo "    [+] $t"
  else
    echo "    [-] $t  (missing — 'ts' is in the moreutils package)"
  fi
done

echo
echo "[+] Done. Workspace: $ROOT"
echo "    Start each shell with:  source \"$ROOT/env.sh\""
echo "    Then: fill in scope/roe.md + scope/targets.txt before you touch anything."
