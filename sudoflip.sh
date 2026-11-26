#!/usr/bin/env bash
#
# sudoflip — flip full passwordless sudo for a user on / off
#
#   sudoflip on                 install /etc/sudoers.d/opencode-all  (NOPASSWD: ALL)
#   sudoflip off                remove it again
#   sudoflip off --drop-wifi    also remove the scoped /etc/sudoers.d/opencode-wifi
#   sudoflip status             show current state
#   sudoflip verify             re-check that passwordless sudo is actually in effect
#   sudoflip agents             audit every known AI agent's sudo access
#
# Flags may appear before OR after the subcommand:
#   --dry-run          preview without touching sudoers
#   --user <name>      target a specific user (default: the invoking user,
#                      or SUDO_USER when invoked as root)
#   --drop-wifi        (off only) also remove the scoped opencode-wifi drop-in
#   --elevate <mode>   how to escalate: auto (default) | sudo | pkexec
#   --yes / -y         accepted for compatibility; nothing ever prompts
#   -i / --interactive force the arrow-key menu even if a command was given
#
# SAFETY: the rule is rendered to a temp file and validated with `visudo -cf`
# BEFORE it is ever copied into /etc/sudoers.d. A malformed sudoers file can
# lock you out of sudo entirely, so we never write an unvalidated byte.
#
# FIXED IN THIS VERSION:
#   * verification now runs AS THE TARGET USER, not as root. Running
#     `sudo -n -k true` as root always succeeds and used to print a bogus
#     "FULL SUDO OK" even when the drop-in had no effect.
#   * "off" now does a live re-check and reports accurately if some other
#     sudoers entry still grants passwordless access.
#   * "on" is idempotent and tightens its own file mode.
#
set -euo pipefail

DROPIN="/etc/sudoers.d/opencode-all"
WIFI_DROPIN="/etc/sudoers.d/opencode-wifi"
SUDOERS="/etc/sudoers"
# Backups live OUTSIDE /etc/sudoers.d on purpose: sudo parses that directory
# and a stray file in it could shadow or break the real policy.
BACKUP_DIR="/var/backups/sudoflip"

# ---------------------------------------------------------------- styling --
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  R=$'\033[0m'; B=$'\033[1m'; DIM=$'\033[2m'; ITAL=$'\033[3m'
  RED=$'\033[31m'; GRN=$'\033[32m'; YLW=$'\033[33m'
  BLU=$'\033[34m'; MAG=$'\033[35m'; CYN=$'\033[36m'
else
  R=""; B=""; DIM=""; ITAL=""
  RED=""; GRN=""; YLW=""; BLU=""; MAG=""; CYN=""
fi
SPIN=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
SUDO_BIN="$(command -v sudo || true)"

# ------------------------------------------------------------------ state --
CURRENT_USER="$(id -un)"
TARGET_USER=""
CMD=""
DRY=0
DROP_WIFI=0
ELEV_OVERRIDE=""
ELEV=""
ASSUME_YES=0
FORCE_MENU=0

TMPFILE=""
cleanup() { [ -n "$TMPFILE" ] && [ -e "$TMPFILE" ] && rm -f "$TMPFILE"; return 0; }
trap cleanup EXIT

# --------------------------------------------------------------- eye candy --
banner() {
  printf '%s' "${CYN}${B}"
  cat <<'EOF'
 _____ _   _ _____ ____   __  __ _   _ _   _ _   _ ___ _   _  ____
|  ___| | | | ____/ ___| |  \/  | | | | \ | | \ | |_ _| \ | |/ ___|
| |_  | |_| |  _| \___ \ | |\/| | | | |  \| |  \| || ||  \| | |  _
|  _| |  _  | |___ ___) || |  | | |_| | |\  | |\  || || |\  | | |_| |
|_|   |_| |_|_____|____/ |_|  |_|\___/|_| \_|_| \_|___|_| \_|\____|
EOF
  printf '%s\n' "${R}"
  printf '  %s%s%s\n' "${DIM}" "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" "${R}"
  printf '  %spasswordless sudo toggle  %s→%s  %s%s%s\n\n' \
    "${DIM}" "${CYN}" "${R}" "${B}" "$CURRENT_USER" "${R}"
}

# Run a command quietly with a spinner; dump its output only on failure.
run_step() {
  local label="$1" log rc=0 pid i
  shift
  log="$(mktemp)"
  printf '%s  →%s %s ' "${BLU}" "${R}" "${label}"
  if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    "$@" >"$log" 2>&1 &
    pid=$!
    i=0
    while kill -0 "$pid" 2>/dev/null; do
      printf '%s' "${SPIN[$((i % ${#SPIN[@]}))]}"
      sleep 0.09
      printf '\b'
      i=$((i + 1))
    done
    wait "$pid" || rc=$?
  else
    "$@" >"$log" 2>&1 || rc=$?
  fi
  if [ "$rc" -eq 0 ]; then
    printf '%sok%s\n' "${GRN}${B}" "${R}"
  else
    printf '%sFAILED%s\n' "${RED}${B}" "${R}"
    if [ -s "$log" ]; then sed 's/^/      /' "$log" >&2; fi
  fi
  rm -f "$log"
  return "$rc"
}

# A small bordered summary panel. Values are plain text so columns align.
panel() {
  local title="$1" i nfill top=""
  shift
  # Build borders by concatenating the literal glyph: `tr ' ' '─'` mangles
  # multibyte UTF-8 on some systems (emits a bare 0xe2 byte per cell).
  local bottom=""
  for ((i = 0; i < 61; i++)); do bottom+="─"; done
  nfill=$(( 57 - ${#title} ))
  [ "$nfill" -lt 0 ] && nfill=0
  for ((i = 0; i < nfill; i++)); do top+="─"; done
  printf '  %s┌─ %s%s %s %s%s┐%s\n' "${CYN}" "${B}" "$title" "${R}" "${top}" "${CYN}" "${R}"
  while [ $# -gt 0 ]; do
    printf '  %s│%s %-20s %-38s %s│%s\n' "${CYN}" "${R}" "$1" "$2" "${CYN}" "${R}"
    shift 2
  done
  printf '  %s└%s%s┘%s\n' "${CYN}" "${bottom}" "${CYN}" "${R}"
}

# ------------------------------------------------------- core correctness --
# THE BIG FIX: verify NOPASSWD for a SPECIFIC user, ignoring cached tickets.
# `sudo -n true` alone is not a valid test (a cached credential satisfies it),
# and running it as root always succeeds regardless of sudoers. `-k` tells sudo
# to ignore the cache; runuser makes the check apply to the target account.
nopasswd_for_user() {
  local u="$1"
  [ -n "$SUDO_BIN" ] || return 1
  if [ "$(id -un)" = "$u" ]; then
    "$SUDO_BIN" -n -k true 2>/dev/null
  elif [ "$(id -u)" -eq 0 ] && command -v runuser >/dev/null 2>&1; then
    runuser -u "$u" -- "$SUDO_BIN" -n -k true 2>/dev/null
  elif [ "$(id -u)" -eq 0 ] && command -v su >/dev/null 2>&1; then
    su -s /bin/sh -c "$SUDO_BIN -n -k true" "$u" >/dev/null 2>&1
  else
    return 1
  fi
}

nopasswd_active() { nopasswd_for_user "$CURRENT_USER"; }

# A sudoers username must be a plain POSIX-ish token. Reject anything that
# could be parsed as syntax (spaces, commas, colons, wildcards, leading '-').
valid_user() {
  case "$1" in
    ''|-*) return 1 ;;
    *[!A-Za-z0-9_.-]*) return 1 ;;
    *) return 0 ;;
  esac
}

rule() { printf '%s ALL=(ALL:ALL) NOPASSWD: ALL' "$CURRENT_USER"; }

# ------------------------------------------------------- elevation backend --
# Pick how root commands are run. This matters for non-interactive use (an
# agent, a cron job): `sudo -v` needs a tty to read a password, so a purely
# sudo-based flow cannot bootstrap itself without one.
detect_elevation() {
  if [ -n "$ELEV_OVERRIDE" ]; then
    ELEV="$ELEV_OVERRIDE"
    return 0
  fi
  if nopasswd_active; then ELEV="sudo"; return 0; fi
  if command -v pkexec >/dev/null 2>&1; then ELEV="pkexec"; return 0; fi
  ELEV="sudo"
}

as_root() {
  case "$ELEV" in
    pkexec) pkexec "$@" ;;
    sudo)   "$SUDO_BIN" "$@" ;;
    *)      "$@" ;;
  esac
}

need_sudo() {
  case "$ELEV" in
    pkexec)
      if ! pkexec true 2>/dev/null; then
        printf '%s  ✗%s polkit (pkexec) refused the request.\n' "${RED}" "${R}" >&2
        printf '    %sre-run with --elevate sudo from a terminal with a password prompt%s\n' \
          "${DIM}" "${R}" >&2
        exit 1
      fi
      ;;
    sudo)
      if nopasswd_active; then return 0; fi
      # `sudo -v` is not covered by NOPASSWD unless *every* entry for the user
      # carries the tag, so a plain %sudo rule makes this prompt (and a prompt
      # needs a tty). Establish credentials here, before any spinner starts.
      if ! "$SUDO_BIN" -v 2>/dev/null; then
        printf '%s  ✗%s cannot elevate via sudo.\n' "${RED}" "${R}" >&2
        printf '    %srun this from a terminal where you can enter your sudo password%s\n' \
          "${DIM}" "${R}" >&2
        printf '    %s(no tty? sudo -v needs one to read the password — use a terminal,%s\n' \
          "${DIM}" "${R}" >&2
        printf '    %s or try --elevate pkexec)%s\n' "${DIM}" "${R}" >&2
        exit 1
      fi
      ;;
  esac
}

invalidate_tickets() {
  local u="$1"
  if [ "$(id -un)" = "$u" ]; then
    "$SUDO_BIN" -k >/dev/null 2>&1 || true
  elif command -v runuser >/dev/null 2>&1; then
    runuser -u "$u" -- "$SUDO_BIN" -k >/dev/null 2>&1 || true
  fi
}

rollback_dropin() {
  local backup="${1:-}"
  if [ -n "$backup" ] && [ -e "$backup" ]; then
    as_root install -m 440 -o root -g root "$backup" "$DROPIN"
    as_root rm -f "$backup"
    printf '%s  ·%s restored previous %s from backup; sudo left unchanged.%s\n' \
      "${YLW}" "${R}" "$DROPIN" "${R}" >&2
  else
    as_root rm -f "$DROPIN"
    printf '%s  ·%s removed %s; sudo left unchanged.%s\n' \
      "${YLW}" "${R}" "$DROPIN" "${R}" >&2
  fi
}

check_includedir() {
  local line="" pat='^[[:space:]]*[@#]*includedir[[:space:]]+/etc/sudoers\.d'
  if [ -r "$SUDOERS" ]; then
    line="$(grep -Ei "$pat" "$SUDOERS" 2>/dev/null || true)"
  fi
  if [ -z "$line" ] && [ -n "$SUDO_BIN" ]; then
    line="$("$SUDO_BIN" -n grep -Ei "$pat" "$SUDOERS" 2>/dev/null || true)"
  fi
  if [ -z "$line" ] && [ -n "$ELEV" ] && [ "$ELEV" != "sudo" ]; then
    line="$(as_root grep -Ei "$pat" "$SUDOERS" 2>/dev/null || true)"
  fi
  if [ -n "$line" ]; then
    printf '%s  ✓%s %s includes drop-ins: %s%s%s\n' \
      "${GRN}" "${R}" "$SUDOERS" "${DIM}" "$line" "${R}"
  else
    printf '%s  ·%s no includedir line parsed — will confirm by live test after install.\n' \
      "${YLW}" "${R}"
  fi
  return 0
}

# Never prompt. --yes/-y is still accepted so existing scripts keep working,
# but the tool is intentionally non-interactive: it just runs.
confirm_on() { return 0; }

# ------------------------------------------------------------------ on -----
cmd_on() {
  local dry="${1:-0}" backup="" body perms nbackups
  banner

  if [ "$CURRENT_USER" = "root" ]; then
    printf '%s  ✗%s refusing to target root: "root ALL=(ALL:ALL) NOPASSWD: ALL" is a no-op\n' \
      "${RED}" "${R}" >&2
    printf '    %s(root already has full access; the rule would grant nothing to anyone)%s\n' \
      "${DIM}" "${R}" >&2
    printf '    %suse --user <name> to target a specific account%s\n' "${DIM}" "${R}" >&2
    exit 1
  fi

  confirm_on

  # Idempotence: if the rule is already installed AND already effective, stop.
  if [ -e "$DROPIN" ] && nopasswd_active; then
    printf '%s  ✓%s already ON and verified for %s — nothing to do.%s\n' \
      "${GRN}" "${R}" "$CURRENT_USER" "${R}"
    printf '\n'
    status_panel
    return 0
  fi

  printf '%s  →%s installing rule: %s%s%s\n' "${BLU}" "${R}" "${B}" "$(rule)" "${R}"
  TMPFILE="$(mktemp)"
  printf '%s\n' "$(rule)" >"$TMPFILE"

  if ! run_step "visudo -cf (rule)" visudo -cf "$TMPFILE"; then
    printf '%s  ✗%s refusing to install an invalid rule. sudoers untouched.\n' \
      "${RED}" "${R}" >&2
    exit 1
  fi

  detect_elevation

  if [ "$dry" -eq 1 ]; then
    check_includedir
    printf '%s  ·%s dry-run: would install as %s (mode 440)%s\n' \
      "${YLW}" "${R}" "$DROPIN" "${R}"
    printf '%s  ·%s nothing was changed.%s\n' "${YLW}" "${R}" "${R}"
    return 0
  fi

  need_sudo
  check_includedir

  if [ -e "$DROPIN" ]; then
    as_root mkdir -p "$BACKUP_DIR"
    backup="$BACKUP_DIR/opencode-all.$(date +%Y%m%d%H%M%S).$$"
    as_root cp -a "$DROPIN" "$backup"
    printf '%s  →%s backed up existing drop-in to %s\n' "${BLU}" "${R}" "$backup"
  fi

  if ! run_step "install $DROPIN (0440 root:root)" as_root install -m 440 -o root -g root "$TMPFILE" "$DROPIN"; then
    rollback_dropin "$backup"
    exit 1
  fi

  # Visudo the ENTIRE resulting configuration, not just our snippet.
  if ! run_step "visudo -c (full config)" as_root visudo -c "$SUDOERS"; then
    printf '%s  ✗%s resulting sudoers configuration is invalid — rolling back.\n' \
      "${RED}" "${R}" >&2
    rollback_dropin "$backup"
    exit 1
  fi

  if [ -n "$backup" ]; then
    as_root sh -c "ls -1t '$BACKUP_DIR'/opencode-all.* 2>/dev/null | tail -n +6 | xargs -r rm -f" || true
  fi

  printf '%s  →%s verifying live as %s ... ' "${BLU}" "${R}" "${CURRENT_USER}"
  if nopasswd_active; then
    printf '%sFULL SUDO OK%s\n' "${GRN}${B}" "${R}"
  else
    printf '%sFAILED%s\n' "${RED}${B}" "${R}"
    printf '%s  ✗ drop-in did not take effect — rolling back automatically.%s\n' \
      "${RED}" "${R}" >&2
    rollback_dropin "$backup"
    printf '%s    check: sudo grep -n includedir /etc/sudoers%s\n' "${DIM}" "${R}" >&2
    exit 1
  fi

  body="$(as_root cat "$DROPIN" 2>/dev/null || printf '(root-only)')"
  perms="$(stat -c '%U:%G %a' "$DROPIN" 2>/dev/null || printf '?')"
  nbackups="$(as_root sh -c "ls -1 '$BACKUP_DIR'/opencode-all.* 2>/dev/null | wc -l" 2>/dev/null || printf '?')"
  printf '\n'
  panel "PASSWORDLESS SUDO: ON" \
    "user"        "$CURRENT_USER" \
    "drop-in"     "$DROPIN" \
    "permissions" "$perms" \
    "rule"        "$body" \
    "backups"     "$nbackups kept (max 5)" \
    "live test"   "sudo -n -k true as $CURRENT_USER: PASS"
  printf '\n  %s%s✓%s ON  %srevoke with: sudoflip.sh off%s\n\n' \
    "${GRN}${B}" "" "${R}" "${DIM}" "${R}"
}

# ----------------------------------------------------------------- off -----
cmd_off() {
  local dry="${1:-0}" drop_wifi="${2:-0}"
  banner
  if [ ! -e "$DROPIN" ]; then
    printf '%s  ·%s %s not present — already off.\n' "${YLW}" "${R}" "$DROPIN"
  else
    printf '%s  →%s removing %s\n' "${BLU}" "${R}" "$DROPIN"
    if [ "$dry" -eq 1 ]; then
      printf '%s  ·%s dry-run: nothing was changed.%s\n' "${YLW}" "${R}" "${R}"
    else
      detect_elevation
      need_sudo
      as_root rm -f "$DROPIN"
      printf '%s  ✓%s removed.%s\n' "${GRN}" "${R}" "${R}"
    fi
  fi

  if [ "$drop_wifi" -eq 1 ]; then
    if [ ! -e "$WIFI_DROPIN" ]; then
      printf '%s  ·%s %s not present.\n' "${YLW}" "${R}" "$WIFI_DROPIN"
    else
      printf '%s  →%s removing %s\n' "${BLU}" "${R}" "$WIFI_DROPIN"
      if [ "$dry" -eq 1 ]; then
        printf '%s  ·%s dry-run: nothing was changed.%s\n' "${YLW}" "${R}" "${R}"
      else
        detect_elevation
        need_sudo
        as_root rm -f "$WIFI_DROPIN"
        printf '%s  ✓%s removed.%s\n' "${GRN}" "${R}" "${R}"
      fi
    fi
  fi

  if [ "$dry" -eq 0 ] && [ -e "$DROPIN" ]; then
    printf '%s  ✗%s %s still exists.\n' "${RED}" "${R}" "$DROPIN" >&2
    exit 1
  fi

  if [ "$dry" -eq 0 ]; then
    # Removing the rule does NOT revoke an already-cached ticket.
    invalidate_tickets "$CURRENT_USER"
    printf '%s  →%s verifying live as %s ... ' "${BLU}" "${R}" "$CURRENT_USER"
    if nopasswd_active; then
      printf '%sSTILL ACTIVE%s\n' "${YLW}${B}" "${R}"
      printf '%s  !%s another sudoers entry still grants passwordless sudo.%s\n' \
        "${YLW}" "${R}" "${R}"
      printf '    %scheck: sudo -n -l  /  grep -r NOPASSWD /etc/sudoers.d%s\n' \
        "${DIM}" "${R}"
    else
      printf '%sBLOCKED%s\n' "${GRN}${B}" "${R}"
      printf '\n  %s%s✓%s OFF  %s sudo now asks for your password.%s\n' \
        "${GRN}${B}" "" "${R}" "${DIM}" "${R}"
    fi
    printf '%s  ·%s cleared cached sudo credentials for %s.%s\n' \
      "${DIM}" "${R}" "$CURRENT_USER" "${R}"
    printf '%s  ·%s sudo tickets are per-TTY; other terminals keep theirs%s\n' \
      "${DIM}" "${R}" "${R}"
    printf '%s      until timestamp_timeout expires (15 minutes by default).%s\n' \
      "${DIM}" "${R}"
  fi
  return 0
}

# -------------------------------------------------------------- status -----
# Panel only — no banner, so callers that already printed one don't double it.
status_panel() {
  local live installed body perms
  installed="no"
  [ -e "$DROPIN" ] && installed="yes"
  if nopasswd_active; then live="WORKING (verified)"; else live="BLOCKED"; fi

  if [ "$installed" = "yes" ]; then
    body="$(as_root cat "$DROPIN" 2>/dev/null || printf '(root-only, unreadable)')"
    perms="$(stat -c '%U:%G %a' "$DROPIN" 2>/dev/null || printf '?')"
  else
    body="(none)"
    perms="-"
  fi

  panel "SUDOFLIP STATUS" \
    "target user"  "$CURRENT_USER" \
    "drop-in"      "$([ "$installed" = yes ] && printf 'present' || printf 'absent')" \
    "path"         "$DROPIN" \
    "permissions"  "$perms" \
    "rule"         "$body" \
    "live check"   "$live" \
    "wifi drop-in" "$([ -e "$WIFI_DROPIN" ] && printf 'present' || printf 'none')"
  printf '\n  %s%s→%s %s\n\n' "${DIM}" "${BLU}" "${R}" \
    "$([ "$installed" = yes ] && echo 'sudoflip off   # revoke' || echo 'sudoflip on    # enable')"
  return 0
}

cmd_status() {
  banner
  status_panel
}

# -------------------------------------------------------------- verify -----
cmd_verify() {
  banner
  printf '%s  →%s checking passwordless sudo for %s ... ' "${BLU}" "${R}" "$CURRENT_USER"
  if nopasswd_active; then
    printf '%sACTIVE%s\n' "${GRN}${B}" "${R}"
    printf '%s  ✓%s sudo -n -k true AS %s succeeded — NOPASSWD is genuinely in effect.%s\n' \
      "${GRN}" "${R}" "$CURRENT_USER" "${R}"
    return 0
  else
    printf '%sNOT ACTIVE%s\n' "${RED}${B}" "${R}"
    printf '%s  ✗%s cached credentials ignored, target user checked — this is the real answer.%s\n' \
      "${RED}" "${R}" "${R}" >&2
    return 1
  fi
}

# ------------------------------------------------------------------ menu ---
MENU_ITEMS=(
  "on      enable full passwordless sudo"
  "off     revoke it"
  "status  show current state"
  "verify  live NOPASSWD check"
  "agents  audit all AI agents"
  "help    full usage"
  "quit"
)

# Every widely published coding agent we can detect by binary name. sudoers
# access is per-user, so detection is only about each tool's OWN prompt layer.
AGENTS=(
  "claude:Claude Code"
  "codex:Codex CLI"
  "opencode:OpenCode"
  "cline:Cline CLI"
  "cursor-agent:Cursor agent CLI"
  "cursor:Cursor desktop CLI"
  "gemini:Gemini CLI"
  "aider:Aider"
  "amp:Amp"
  "goose:Goose"
  "crush:Crush"
  "windsurf:Windsurf"
  "kiro:Kiro"
  "qoder:Qoder"
  "trae:Trae"
  "copilot:Copilot CLI"
  "openhands:OpenHands"
  "continue:Continue"
  "cody:Cody"
  "roo:Roo Code"
  "kilo:Kilo Code"
  "junie:Junie"
  "augment:Augment"
  "codeium:Codeium"
  "tabnine:Tabnine"
  "replit:Replit"
)

render_menu() {
  local sel="$1" i
  printf '\033[H\033[2J'
  banner
  printf '  %sPick an action  %s(↑/↓ or j/k, Enter to run, q to quit)%s\n\n' \
    "${ITAL}${DIM}" "${CYN}" "${R}"
  for i in "${!MENU_ITEMS[@]}"; do
    if [ "$i" -eq "$sel" ]; then
      printf '  %s%s❯ %s%s%s\n' "${CYN}${B}" "${GRN}" "${MENU_ITEMS[$i]}" "${R}"
    else
      printf '    %s%s%s\n' "${DIM}" "${MENU_ITEMS[$i]}" "${R}"
    fi
  done
  printf '\n'
}

interactive_menu() {
  local sel=0 key k2 k3 n=${#MENU_ITEMS[@]}
  tput civis 2>/dev/null || true
  while :; do
    render_menu "$sel"
    key=""
    IFS= read -rsn1 key || { tput cnorm 2>/dev/null || true; return 1; }
    case "$key" in
      $'\033')
        k2=""; k3=""
        IFS= read -rsn1 -t 0.1 k2 || true
        IFS= read -rsn1 -t 0.1 k3 || true
        case "$k3" in
          A) sel=$(( (sel - 1 + n) % n )) ;;
          B) sel=$(( (sel + 1) % n )) ;;
        esac
        ;;
      j) sel=$(( (sel + 1) % n )) ;;
      k) sel=$(( (sel - 1 + n) % n )) ;;
      '')
        tput cnorm 2>/dev/null || true
        case "$sel" in
          0) CMD=on ;;
          1) CMD=off ;;
          2) CMD=status ;;
          3) CMD=verify ;;
          4) CMD=agents ;;
          5) CMD=help ;;
          6) return 1 ;;
        esac
        # Clear the menu before the action prints its own banner.
        printf '\033[H\033[2J'
        return 0
        ;;
      q|Q) tput cnorm 2>/dev/null || true; return 1 ;;
    esac
  done
}

# -------------------------------------------------------------- agents -----
# sudoers grants access to a USER, not to a product. Every agent below runs as
# $CURRENT_USER and therefore inherits the same NOPASSWD rule. What differs is
# each tool's own permission layer; this audit reports those gates too.
cmd_agents() {
  banner
  local entry name label bin found=0 uhome mode vals live
  uhome="$(getent passwd "$CURRENT_USER" 2>/dev/null | cut -d: -f6)"
  [ -n "$uhome" ] || uhome="$HOME"

  printf '%s  →%s auditing AI agents on this box  %s(user: %s)%s\n\n' \
    "${BLU}" "${R}" "${DIM}" "$CURRENT_USER" "${R}"
  printf '  %s%-24s %-11s %s%s\n' "${B}" "AGENT" "STATUS" "BINARY" "${R}"
  for entry in "${AGENTS[@]}"; do
    name="${entry%%:*}"
    label="${entry#*:}"
    # type -P ignores shell builtins (e.g. `continue`) — only real binaries count.
    bin="$(type -P "$name" 2>/dev/null || true)"
    if [ -n "$bin" ]; then
      found=$((found + 1))
      printf '  %s%-24s%s %-11s %s\n' "${CYN}" "$label" "${R}" "installed" "$bin"
    else
      printf '  %s%-24s%s %s%-11s%s %s\n' "${DIM}" "$label" "${R}" "${DIM}" "not found" "${R}" "-"
    fi
  done

  printf '\n  %s%sAgent-level permission gates%s\n' "${B}" "${CYN}" "${R}"
  if [ -f "$uhome/.claude/settings.json" ]; then
    mode="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("permissions",{}).get("defaultMode","ask (default)"))' \
      "$uhome/.claude/settings.json" 2>/dev/null || printf 'unreadable')"
    printf '  %-24s %s\n' "Claude Code" "$mode"
  fi
  if [ -f "$uhome/.codex/config.toml" ]; then
    vals="$(python3 -c 'import tomllib,sys; d=tomllib.load(open(sys.argv[1],"rb")); print("approval="+str(d.get("approval_policy","default"))+", sandbox="+str(d.get("sandbox_mode","default")))' \
      "$uhome/.codex/config.toml" 2>/dev/null || printf 'unreadable')"
    printf '  %-24s %s\n' "Codex CLI" "$vals"
    printf '  %-24s %s\n' "Codex sudo rule" \
      "$([ -f "$uhome/.codex/rules/default.rules" ] && printf 'present' || printf 'none')"
  fi
  if [ -f "$uhome/.config/opencode/opencode.json" ] || [ -f "$uhome/.config/opencode/opencode.jsonc" ]; then
    printf '  %-24s %s\n' "OpenCode" "shell allowed by default policy"
  fi
  printf '  %-24s %s\n' "Cline CLI" "auto-approve on by default"

  printf '\n  %s%sOS-level check (shared by every agent above)%s\n' "${B}" "${CYN}" "${R}"
  printf '  %-24s ' "sudo -n -k true as $CURRENT_USER"
  if nopasswd_active; then
    live="PASS - full NOPASSWD"
    printf '%sPASS%s\n' "${GRN}${B}" "${R}"
  else
    live="BLOCKED"
    printf '%sBLOCKED%s\n' "${RED}${B}" "${R}"
  fi

  # Agents spawn shells with their own stripped-down environment and no tty.
  printf '  %-24s ' "clean-env subprocess"
  if env -i PATH=/usr/bin:/bin HOME="$uhome" /bin/sh -c 'sudo -n -k true' 2>/dev/null; then
    printf '%sPASS%s\n' "${GRN}${B}" "${R}"
  else
    printf '%sBLOCKED%s\n' "${RED}${B}" "${R}"
  fi

  printf '\n'
  panel "AGENT SUDO AUDIT" \
    "user"        "$CURRENT_USER" \
    "agents found" "$found" \
    "shell rule"  "$(rule)" \
    "live test"   "$live" \
    "scope"       "per-user: all agents inherit"
  printf '\n'
}

# ---------------------------------------------------------------- help -----
usage() {
  banner
  printf '%sUsage:%s sudoflip <on|off|status|verify> [--dry-run] [--user <name>] [--drop-wifi] [--elevate <mode>] [--yes]\n\n' \
    "${B}" "${R}"
  printf '  %son%s       install  %s  (full NOPASSWD: ALL)\n' "${GRN}" "${R}" "$DROPIN"
  printf '  %soff%s      remove it;  --drop-wifi also removes %s\n' "${YLW}" "${R}" "$WIFI_DROPIN"
  printf '  %sstatus%s   show current state\n' "${CYN}" "${R}"
  printf '  %sverify%s   confirm passwordless sudo is really in effect\n' "${CYN}" "${R}"
  printf '  %sagents%s   audit every known AI agent (and their permission gates)\n' "${CYN}" "${R}"
  printf '\n  %s--dry-run%s   preview without touching sudoers\n' "${DIM}" "${R}"
  printf '  %s--user%s     target a specific user (default: invoking user, or SUDO_USER if root)\n' "${DIM}" "${R}"
  printf '  %s--elevate%s  how to elevate: auto (default) | sudo | pkexec\n' "${DIM}" "${R}"
  printf '  %s--yes%s      accepted for compatibility; the tool never prompts\n' "${DIM}" "${R}"
  printf '  %s-i%s         force the arrow-key menu\n' "${DIM}" "${R}"
  printf '\n  %s! warning: "on" lets any process running as %s run anything as root%s\n' \
    "${RED}" "$CURRENT_USER" "${R}"
  printf '    %swith no prompt. Press Enter with no command for the interactive menu.%s\n' \
    "${RED}" "${R}"
}

# ---------------------------------------------------------------- main ----
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)   DRY=1; shift ;;
    --drop-wifi) DROP_WIFI=1; shift ;;
    --yes|-y)    ASSUME_YES=1; shift ;;
    -i|--interactive) FORCE_MENU=1; shift ;;
    --user)
      if [ $# -lt 2 ]; then
        printf '%s--user requires a value%s\n' "${RED}" "${R}" >&2
        exit 2
      fi
      TARGET_USER="$2"; shift 2 ;;
    --user=*)    TARGET_USER="${1#--user=}"; shift ;;
    --elevate)
      if [ $# -lt 2 ]; then
        printf '%s--elevate requires a value%s\n' "${RED}" "${R}" >&2
        exit 2
      fi
      ELEV_OVERRIDE="$2"; shift 2 ;;
    --elevate=*) ELEV_OVERRIDE="${1#--elevate=}"; shift ;;
    -h|--help)   CMD="help"; shift ;;
    -*)          printf '%sunknown flag: %s%s\n' "${RED}" "$1" "${R}" >&2; usage; exit 2 ;;
    *)
      if [ -z "$CMD" ]; then
        CMD="$1"; shift
      else
        printf '%sunexpected argument: %s%s\n' "${RED}" "$1" "${R}" >&2
        usage; exit 2
      fi ;;
  esac
done

case "$ELEV_OVERRIDE" in
  ""|auto|sudo|pkexec) ;;
  *) printf '%sinvalid --elevate mode: %s (use auto, sudo or pkexec)%s\n' \
       "${RED}" "$ELEV_OVERRIDE" "${R}" >&2; exit 2 ;;
esac

if [ -n "$TARGET_USER" ]; then
  CURRENT_USER="$TARGET_USER"
elif [ "$(id -un)" = "root" ] && [ -n "${SUDO_USER:-}" ]; then
  CURRENT_USER="$SUDO_USER"
fi

if [ "$CMD" != "help" ] && [ -n "$CMD" ] && ! valid_user "$CURRENT_USER"; then
  printf '%s  ✗%s refusing to write a rule for invalid user name: %s\n' \
    "${RED}" "${R}" "$CURRENT_USER" >&2
  exit 1
fi

if [ -n "$CURRENT_USER" ] && [ "$CURRENT_USER" != "root" ] && ! id -u "$CURRENT_USER" >/dev/null 2>&1; then
  printf '%s  ✗%s no such user: %s\n' "${RED}" "${R}" "$CURRENT_USER" >&2
  exit 1
fi

if [ "$FORCE_MENU" -eq 1 ] || { [ -z "$CMD" ] && [ -t 0 ]; }; then
  interactive_menu || exit 0
fi

[ -z "$CMD" ] && { usage; exit 0; }

case "$CMD" in
  on)     cmd_on "$DRY" ;;
  off)    cmd_off "$DRY" "$DROP_WIFI" ;;
  status) cmd_status ;;
  verify) cmd_verify ;;
  agents) cmd_agents ;;
  help|-h|--help) usage ;;
  *) printf '%sunknown command: %s%s\n' "${RED}" "$CMD" "${R}" >&2; usage; exit 2 ;;
esac
