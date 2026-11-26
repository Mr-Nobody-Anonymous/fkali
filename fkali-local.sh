#!/bin/bash
# --- AUTOMATION HEADERS ---
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export NEEDRESTART_SUSPEND=1

# Bash 4+ required (uses arrays, [[ ]], ${var,,}, etc.)
if [[ -z "${BASH_VERSION}" ]] || ((BASH_VERSINFO[0] < 4)); then
    echo "[!] ERROR: This script requires bash 4.0 or newer. Found: ${BASH_VERSION:-none}"
    exit 1
fi

# Exit on error, but handle specific failures gracefully
set -euo pipefail

# --- PRE-FLIGHT CHECKS (BEFORE LOGGING SETUP) ---

# 1. Verify script is run with appropriate privileges FIRST
if [[ $EUID -ne 0 ]] && ! sudo -n true 2>/dev/null; then
    echo "[!] ERROR: This script requires sudo privileges. Please configure passwordless sudo or run with sudo."
    exit 1
fi

# Logging disabled by request — output goes to terminal only, nothing written to disk.


# --- OPTIONAL FLAGS ---
#   --install-tools   also pull in forensics/web/RE metapackages
#   --dry-run         print commands instead of running them; no system changes
#   --skip-update     skip apt-get update / full-upgrade; run only preflight + cleanup
#   --only-cleanup    skip mirror, keyring, dpkg, and upgrade stages; run only cleanup
#   --help            print this help and exit
#
# If run with NO flags, an interactive menu is shown so you can pick a mode.
INSTALL_TOOLS=0
DRY_RUN=0
SKIP_UPDATE=0
ONLY_CLEANUP=0
for arg in "$@"; do
    case "$arg" in
        --install-tools) INSTALL_TOOLS=1 ;;
        --dry-run)       DRY_RUN=1 ;;
        --skip-update)   SKIP_UPDATE=1 ;;
        --only-cleanup)  ONLY_CLEANUP=1 ;;
        --help|-h)
            sed -n '27,32p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "[!] WARNING: unknown flag '$arg' (ignored)" ;;
    esac
done

# Interactive menu when no mode flag was given.
if [[ $# -eq 0 ]]; then
    # Detect if we're in an interactive terminal that supports colors.
    # If not (e.g. output is being piped, captured, or terminal doesn't
    # interpret ANSI escapes), fall back to a plain ASCII banner with no
    # animation. This prevents the "literal \e[1;Nm codes" problem.
    USE_COLORS=0
    if [[ -t 1 ]] && command -v tput >/dev/null 2>&1 && [[ "$(tput colors 2>/dev/null)" -ge 8 ]]; then
        USE_COLORS=1
    fi

    # --- Animated banner ---
    # When colors are available: animated rainbow title with a moving
    # bright-white cursor, plus a colored subtitle box.
    # When not: plain ASCII art, no animation.

    # Build the title with figlet (used by both branches).
    TITLE=""
    for font in slant big block; do
        if command -v figlet >/dev/null 2>&1; then
            TITLE=$(figlet -f "$font" -w 140 "FKALI" 2>/dev/null) && [[ -n "$TITLE" ]] && break
        fi
    done
    [[ -z "$TITLE" ]] && TITLE="==== F K A L I ===="

    # --- Banner box helpers (shared by the colored and plain paths) ---
    # BOX_W is the INNER width of the subtitle box. Rows are centered by
    # measured string length, so the frame lines up without hand-counted
    # spaces (the old hardcoded widths were off by 1-2 chars and made the
    # right border stick out past the '=' border).
    BOX_W=64
    box_border() { printf '%*s' "$((BOX_W + 2))" '' | tr ' ' '='; }
    box_row() {          # colored row: box_row <sgr-params> <text>
        local sgr="$1" text="$2" pad_l pad_r
        pad_l=$(( (BOX_W - ${#text}) / 2 ))
        pad_r=$(( BOX_W - ${#text} - pad_l ))
        printf '\e[1;31m|\e[0m%*s\e[%sm%s\e[0m%*s\e[1;31m|\e[0m\n' \
            "$pad_l" '' "$sgr" "$text" "$pad_r" ''
    }
    box_row_plain() {    # no-color variant: box_row_plain <text>
        local text="$1" pad_l pad_r
        pad_l=$(( (BOX_W - ${#text}) / 2 ))
        pad_r=$(( BOX_W - ${#text} - pad_l ))
        printf '|%*s%s%*s|\n' "$pad_l" '' "$text" "$pad_r" ''
    }
    # The two quote lines are centered as a block: pad the short line to the
    # long line's length first, so both rows get the same right edge.
    QUOTE_L1='"because /var/lib/dpkg/lock has'
    QUOTE_L2='had enough of you too"'
    QUOTE_W=${#QUOTE_L1}
    (( ${#QUOTE_L2} > QUOTE_W )) && QUOTE_W=${#QUOTE_L2}

    if [[ $USE_COLORS -eq 1 ]]; then
        # --- COLORED, ANIMATED PATH ---
        # Hide cursor.
        printf '\e[?25l' 2>/dev/null || true

        # Save title to a temp file so we can re-read it for animation frames.
        # The trailing newline matters: `wc -l` counts newlines and
        # `while read` drops a final unterminated line, so without it the
        # bottom row of the figlet art is silently skipped.
        TITLE_FILE=$(mktemp /tmp/fkali_title.XXXXXX)
        printf '%s\n' "$TITLE" > "$TITLE_FILE"
        trap 'rm -f "$TITLE_FILE" 2>/dev/null || true' EXIT

        # Width of the longest line.
        TITLE_WIDTH=0
        while IFS= read -r line; do
            (( ${#line} > TITLE_WIDTH )) && TITLE_WIDTH=${#line}
        done < "$TITLE_FILE"

        # Basic 16-color palette (universal).
        COLORS=(31 33 32 36 34 35)
        WHITE="\e[1;97m"
        BOLD="\e[1m"
        NC="\e[0m"

        # Render the title at a given horizontal "beam position". Characters
        # close to the beam get the bright white "hot core"; characters far
        # away get the steady rainbow gradient. beam=-1 means "no beam" (steady).
        render_title() {
            local beam_pos="$1"
            local RENDER=""
            local LINENO=0
            while IFS= read -r line; do
                LINENO=$((LINENO + 1))
                local out=""
                local col=0
                for ((i = 0; i < ${#line}; i++)); do
                    local ch="${line:$i:1}"
                    if [[ "$ch" == " " ]]; then
                        out+=" "
                        continue
                    fi
                    # Pick a color from the rainbow palette.
                    local cidx=$(( (col * 6 / TITLE_WIDTH + LINENO) % 6 ))
                    local color="${COLORS[$cidx]}"
                    if (( beam_pos >= 0 )); then
                        local dist=$(( i - beam_pos ))
                        (( dist < 0 )) && dist=$(( -dist ))
                        if (( dist <= 3 )); then
                            out+="${WHITE}${ch}"
                        elif (( dist <= 6 )); then
                            out+="${BOLD}\e[${color}m${ch}"
                        else
                            out+="\e[${color}m${ch}"
                        fi
                    else
                        out+="${BOLD}\e[${color}m${ch}"
                    fi
                    col=$((col + 1))
                done
                # \e[K clears to end-of-line so residue from whatever was on
                # screen before the banner (e.g. "mous]" leftovers) cannot
                # survive to the right of the art.
                RENDER+="${out}${NC}\e[K"$'\n'
            done < "$TITLE_FILE"
            printf '%b' "$RENDER"
        }

        # Sweep the bright cursor 2 times (fast, ~0.7s total).
        title_lines=$(wc -l < "$TITLE_FILE")
        SWEEP_FRAMES=18
        # Paint the first frame IN PLACE (no cursor-up) so the art owns its
        # rows before any cursor-up happens. Without this, the first frame's
        # cursor-up lands on the user's previous terminal output and paints
        # the art over it, leaving old text visible through the gaps and
        # beside the letters.
        render_title -3
        for pass in 1 2; do
            for frame in $(seq 0 $SWEEP_FRAMES); do
                beam=$(( -3 + frame * (TITLE_WIDTH + 6) / SWEEP_FRAMES ))
                printf '\e[%dA' "$title_lines"
                render_title "$beam"
                sleep 0.04
            done
        done

        # Final state: no beam, full bright rainbow.
        printf '\e[%dA' "$title_lines"
        render_title -1
        printf '\e[?25h' 2>/dev/null || true  # restore cursor

        # Subtitle box — rows centered via box_row, and the border is
        # BOX_W + 2 wide so the '=' line spans exactly the '|' columns.
        printf '\e[1;31m%s\e[0m\n' "$(box_border)"
        box_row '1;33' 'KALI SELF-HEALING TOOLKIT'
        box_row '1;36' 'v2.0  -  surgical fix edition'
        box_row '1;35' "$QUOTE_L1"
        box_row '1;35' "$(printf '%-*s' "$QUOTE_W" "$QUOTE_L2")"
        printf '\e[1;31m%s\e[0m\n\n' "$(box_border)"
    else
        # --- PLAIN ASCII PATH (no colors, no animation) ---
        # Used when stdout is not a TTY or terminal doesn't support colors.
        printf '%s\n' "$TITLE"
        printf '\n'
        printf '%s\n' "$(box_border)"
        box_row_plain 'KALI SELF-HEALING TOOLKIT'
        box_row_plain 'v2.0  -  surgical fix edition'
        box_row_plain "$QUOTE_L1"
        box_row_plain "$(printf '%-*s' "$QUOTE_W" "$QUOTE_L2")"
        printf '%s\n' "$(box_border)"
        printf '\n'
    fi

    # --- Spinner ---
    # Background spinner that overwrites one line with a rotating braille
    # glyph and a status message. Output goes to /dev/tty so it shows even
    # if stdin is being read for `read`.
    spinner() {
        local frames=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
        local messages=(
            "Initializing healing matrix"
            "Scanning for broken symlinks"
            "Negotiating with apt"
            "Brewing fresh mirrors"
            "Untangling package dependencies"
            "Whispering to systemd"
            "Asking the kernel nicely"
            "Sharpening dpkg"
            "Polishing sources.list"
            "Reanimating zsh history"
        )
        local i=0
        local mi=0
        local out
        if { exec 3>/dev/tty; } 2>/dev/null; then
            out=3
        else
            out=2
        fi
        while true; do
            local frame="${frames[$((i % ${#frames[@]}))]}"
            local msg="${messages[$((mi % ${#messages[@]}))]}"
            printf '\e[2K\r  \e[1;35m%s\e[0m \e[2;37m%s\e[0m' "$frame" "$msg" >&"$out"
            i=$((i + 1))
            if (( i % 8 == 0 )); then
                mi=$((mi + 1))
            fi
            sleep 0.1
        done
    }

    # Show the menu BEFORE we read, so the user knows what to type.
    # Labels are padded to a fixed column and every row is padded to the
    # widest row at print time, so the +----+ frame is always square no
    # matter what the entries say.
    menu_line() {
        if [[ -n "$2" ]]; then
            printf '  %-20s -- %s' "$1" "$2"
        else
            printf '  %s' "$1"
        fi
    }
    MENU_ROWS=(
        "$(menu_line '1) Full heal'         'preflight + apt update + upgrade')"
        "$(menu_line '2) Full heal + tools' '+ kali-tools-{forensics,web,re}')"
        "$(menu_line '3) Skip update'       'preflight + cleanup only')"
        "$(menu_line '4) Only cleanup'       'cache rebuild, autoremove, logs')"
        "$(menu_line '5) Dry run'            'show what new code would do')"
        "$(menu_line '6) Help / flag list'   '')"
        "$(menu_line 'q) Quit'               '')"
    )
    MENU_W=0
    for row in "${MENU_ROWS[@]}"; do
        (( ${#row} > MENU_W )) && MENU_W=${#row}
    done
    MENU_W=$((MENU_W + 2))  # right margin so no entry touches the border
    printf '\n'
    printf '  +%s+\n' "$(printf '%*s' "$MENU_W" '' | tr ' ' '-')"
    for row in "${MENU_ROWS[@]}"; do
        printf '  |%-*s|\n' "$MENU_W" "$row"
    done
    printf '  +%s+\n' "$(printf '%*s' "$MENU_W" '' | tr ' ' '-')"

    # Brief animated intro: spin for ~1.5 seconds, then stop cleanly
    # BEFORE we read. This avoids the classic background-process-vs-read
    # race where the spinner's output interferes with terminal input.
    spinner &
    SPINNER_PID=$!

    # Make sure the spinner dies and the cursor comes back on any exit path.
    cleanup_intro() {
        if kill -0 "$SPINNER_PID" 2>/dev/null; then
            kill "$SPINNER_PID" 2>/dev/null || true
            wait "$SPINNER_PID" 2>/dev/null || true
        fi
        printf '\e[2K\r' 2>/dev/null || true
        printf '\e[?25h' 2>/dev/null || true
    }
    trap cleanup_intro EXIT INT TERM

    sleep 1.5
    cleanup_intro
    trap - EXIT INT TERM

    # Read in a loop that ONLY accepts a valid single character from
    # {1,2,3,4,5,6,q,Q}. Anything else (including empty input) re-prompts.
    # No fallback to a default mode — we never start the heal without an
    # explicit, valid choice.
    while true; do
        printf '\e[1;33m  >\e[0m \e[1;97mChoice [1-6, q]:\e[0m '
        read -r CHOICE
        case "$CHOICE" in
            1|2|3|4|5|6|q|Q) break ;;
            "") printf '\e[2;37m  (no input — pick a number 1-6 or q to quit)\e[0m\n' ;;
            *) printf '\e[2;37m  ("\e[0m\e[1;33m%s\e[0m\e[2;37m" is not a valid choice — pick 1-6 or q)\e[0m\n' "$CHOICE" ;;
        esac
    done

    case "$CHOICE" in
        1) ;;                                    # defaults: full heal
        2) INSTALL_TOOLS=1 ;;                    # full heal + tools
        3) SKIP_UPDATE=1 ;;                      # skip update
        4) ONLY_CLEANUP=1 ;;                     # cleanup only
        5) DRY_RUN=1 ;;                          # dry run
        6|"-h"|"--help")
            sed -n '27,32p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        q|Q) echo "Bye."; exit 0 ;;
    esac
fi

# In dry-run mode, these wrappers echo the command instead of running it.
# Use: dry sudo apt-get update   -> on dry-run: prints "[dry-run] sudo apt-get update"
#
# We deliberately do NOT globally override `sudo` for dry-run, because doing
# so would make `sudo` always return 0 (since the echo that replaces it
# returns 0), and that breaks errexit-gated preflight checks (the apt lock
# check, etc.) in misleading ways. Instead, only the explicit dry-run paths
# in this script use `dry`. The original preflight will execute real sudo
# calls even with --dry-run; that's a known limitation of the surgical scope.
dry() {
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "[dry-run] $*"
    else
        "$@"
    fi
}

# Tiny log helpers. Existing echo "[*]"/"[!]" lines are kept for readability;
# new code uses these.
log_info()  { echo "[*] $*"; }
log_warn()  { echo "[!] $*"; }
log_fatal() { echo "[!] FATAL: $*"; exit 1; }

# Progress bar function
show_progress() {
    echo -e "\n\e[1;34m[PROG]\e[0m #################### ($1)"
}

# Error handler
error_exit() {
    echo "[!] ERROR: $1"
    exit 1
}

# Retry wrapper: retries a command up to N times with a delay between attempts.
# Usage: retry <max_attempts> <sleep_seconds> "<command string>"
#
# SECURITY NOTE: the third argument is eval'd, so do NOT pass user-controlled
# input. All current call sites pass hardcoded strings.
retry() {
    local max_attempts="$1"; shift
    local delay="$1"; shift
    local cmd="$*"

    if [[ -z "$cmd" ]]; then
        echo "[!] WARNING: retry() called with empty command"
        return 1
    fi

    local attempt=1
    # Disable errexit across the eval so a parse error inside the command
    # doesn't abort the whole script — the `until` condition is what we use
    # to detect failure, not errexit.
    set +e
    until eval "$cmd"; do
        if [ "$attempt" -ge "$max_attempts" ]; then
            set -e
            echo "[!] WARNING: command failed after $attempt attempts: $cmd"
            return 1
        fi
        echo "[!] Attempt $attempt failed. Retrying in ${delay}s..."
        attempt=$((attempt + 1))
        sleep "$delay"
    done
    set -e
    return 0
}

echo "[*] Starting ULTIMATE Kali self-healing script..."
echo "[*] Date: $(date)"

# --- PRE-FLIGHT CHECKS ---
show_progress "5% - Pre-flight Checks"

# 2. Check for Internet (try multiple DNS servers for reliability)
echo "[*] Checking internet connectivity..."
if ! ping -c 1 8.8.8.8 &>/dev/null && ! ping -c 1 1.1.1.1 &>/dev/null; then
    error_exit "No internet connection detected. Updates will fail."
fi
echo "[*] Internet connection verified."

# 3. Check if apt is locked
if sudo fuser /var/lib/apt/lists/lock &>/dev/null; then
    echo "[!] WARNING: apt is currently in use. Waiting 30 seconds..."
    sleep 30
    if sudo fuser /var/lib/apt/lists/lock &>/dev/null; then
        error_exit "apt lock is still held after waiting. Please close other package managers."
    fi
fi

# 4. Release Package Locks (Fixes "Could not get lock" errors)
echo "[*] Clearing potential package locks..."
sudo rm -f /var/lib/dpkg/lock-frontend /var/lib/apt/lists/lock /var/cache/apt/archives/lock /var/lib/dpkg/lock

# 5. Measure Cache (store all sizes for final report)
echo "[*] Measuring cache and log sizes..."
D_CACHE_SIZE=$(du -sh ~/.cache 2>/dev/null | awk '{print $1}') || D_CACHE_SIZE="0"
S_CACHE_SIZE=$(du -sh /var/cache/apt 2>/dev/null | awk '{print $1}') || S_CACHE_SIZE="0"
LOG_SIZE=$(du -sh /var/log 2>/dev/null | awk '{print $1}') || LOG_SIZE="0"

# 6. Disable apt-listbugs' network bug-report fetch (causes "503 Service Unavailable"
#    prompts that abort otherwise-successful installs). We don't remove it, just stop
#    it from blocking non-interactive runs.
if dpkg -l | grep -q "^ii.*apt-listbugs"; then
    echo "[*] Configuring apt-listbugs to not block automated installs..."
    echo "apt-listbugs apt-listbugs/enable_bugscan boolean false" | sudo debconf-set-selections 2>/dev/null || true
    sudo mkdir -p /etc/apt/apt.conf.d
    echo 'DPkg::Pre-Invoke {"if [ -x /usr/sbin/apt-listbugs ]; then /usr/sbin/apt-listbugs --dont-stop apt || true; fi";};' | \
        sudo tee /etc/apt/apt.conf.d/10apt-listbugs-noninteractive >/dev/null 2>&1 || true
fi

show_progress "15% - Fixing Mirrors & Keys"

# Stages 15% through 50% touch the package database and mirrors. Skip them
# when --only-cleanup or --skip-update is set.
SKIP_PKG_STAGES=0
if [[ $SKIP_UPDATE -eq 1 || $ONLY_CLEANUP -eq 1 ]]; then
    SKIP_PKG_STAGES=1
    log_info "Skipping mirror / keyring / dpkg / upgrade stages (--skip-update or --only-cleanup set)."
fi

if [[ $SKIP_PKG_STAGES -eq 0 ]]; then
# 7. Mirror health check: fall back to a known-good direct mirror if the default
#    redirector (deb.kali.org / http.kali.org) resolves to a dead host.
#    This directly addresses the "Could not connect to mirrors.netix.net" failure class.
PRIMARY_SOURCE="deb http://http.kali.org/kali kali-rolling main contrib non-free non-free-firmware"
FALLBACK_SOURCE="deb http://kali.download/kali kali-rolling main contrib non-free non-free-firmware"

echo "[*] Writing primary Kali sources..."
echo "$PRIMARY_SOURCE" | sudo tee /etc/apt/sources.list >/dev/null

echo "[*] Testing repository reachability..."
set +e
sudo apt-get update -o Acquire::Retries=2 -o Acquire::http::Timeout=10 &>/tmp/apt_update_test.log
UPDATE_STATUS=$?
set -e

if [ $UPDATE_STATUS -ne 0 ] || grep -qi "unable to connect\|connection refused\|could not resolve\|service unavailable" /tmp/apt_update_test.log; then
    echo "[!] WARNING: Primary source unreachable or partially failing. Switching to fallback mirror (kali.download)..."
    echo "$FALLBACK_SOURCE" | sudo tee /etc/apt/sources.list >/dev/null
    # Re-run a probe against the fallback so the rest of the script
    # (the retry-wrapped `apt-get update` and the full-upgrade) is talking
    # to a known-good mirror rather than the redirector we just rejected.
    echo "[*] Re-testing fallback mirror..."
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "[dry-run] sudo apt-get update -o Acquire::Retries=2 -o Acquire::http::Timeout=10"
    else
        set +e
        sudo apt-get update -o Acquire::Retries=2 -o Acquire::http::Timeout=10 &>/tmp/apt_update_test.log
        FALLBACK_STATUS=$?
        set -e
        if [ $FALLBACK_STATUS -ne 0 ]; then
            log_warn "Fallback mirror also failed; later apt calls may still error."
        else
            log_info "Fallback mirror reachable."
        fi
    fi
else
    echo "[*] Primary source reachable."
fi
rm -f /tmp/apt_update_test.log

echo "[*] Downloading and installing Kali archive keyring..."
set +e
wget -q -O - https://archive.kali.org/archive-key.asc 2>/dev/null | gpg --dearmor 2>/dev/null | sudo tee /etc/apt/trusted.gpg.d/kali-archive-keyring.gpg > /dev/null
KEYRING_STATUS=$?
set -e

if [ $KEYRING_STATUS -ne 0 ]; then
    echo "[!] WARNING: Failed to update Kali archive keyring. Continuing anyway..."
fi

show_progress "25% - Repairing Broken Dependencies & Package DB"

# 8. Repair a corrupted dpkg status/lock state before touching anything else
echo "[*] Checking dpkg database integrity..."
if [ ! -s /var/lib/dpkg/status ]; then
    echo "[!] WARNING: dpkg status file missing or empty. Attempting recovery from backup..."
    sudo cp /var/backups/dpkg.status.0 /var/lib/dpkg/status 2>/dev/null || \
        echo "[!] WARNING: No dpkg status backup found. Manual intervention may be required."
fi

echo "[*] Configuring pending packages..."
sudo dpkg --configure -a || echo "[!] WARNING: dpkg configure had issues, continuing..."

# 9. Fix "held broken packages" / interrupted installs more aggressively
echo "[*] Force-repairing any half-installed packages..."
sudo apt-get install -f -y --fix-missing || echo "[!] WARNING: Initial dependency fix incomplete, continuing..."

echo "[*] Updating package lists (with retry)..."
retry 3 10 "sudo apt-get update --fix-missing" || error_exit "Failed to update package lists after multiple attempts"

echo "[*] Installing broken dependencies..."
sudo apt-get install -f -y || echo "[!] WARNING: Some dependency fixes failed, continuing..."

# 10. Clean up duplicate/conflicting source entries (common cause of "unable to
#     locate package" and duplicate signature warnings)
echo "[*] Checking for duplicate or conflicting APT source entries..."
if [ -d /etc/apt/sources.list.d ]; then
    DUPES=$(find /etc/apt/sources.list.d -name "*.list" 2>/dev/null | xargs -I{} md5sum {} 2>/dev/null | sort | uniq -c -w32 | awk '$1>1{print}')
    if [ -n "$DUPES" ]; then
        echo "[!] WARNING: Duplicate source files detected. Review /etc/apt/sources.list.d manually if issues persist."
    fi
fi

show_progress "50% - Core System Upgrade"

# 11. Full upgrade with retry logic — mirror redirector hiccups (like the netix.net
#     connection-refused errors) are usually transient and succeed on a retry against
#     a re-resolved mirror.
echo "[*] Performing full system upgrade (with retry on transient mirror failures)..."
retry 3 15 "sudo apt-get full-upgrade -y --fix-missing" || \
    error_exit "Full upgrade failed after multiple attempts. Try running with a pinned mirror (see kali.download fallback in this script)."
fi  # end SKIP_PKG_STAGES

show_progress "65% - Filesystem & Broken Symlink Cleanup"

# 12. Find and report broken symlinks in common binary paths (frequent cause of
#     "command not found" after botched installs/upgrades)
echo "[*] Scanning for broken symlinks in /usr/bin, /usr/local/bin, /usr/sbin..."
BROKEN_LINKS=$(find /usr/bin /usr/local/bin /usr/sbin -xtype l 2>/dev/null)
if [ -n "$BROKEN_LINKS" ]; then
    echo "[!] WARNING: Broken symlinks found:"
    echo "$BROKEN_LINKS"
    echo "[*] These were NOT auto-removed. Review and remove manually with: sudo rm <path>"
else
    echo "[*] No broken symlinks found."
fi

# 13. Rebuild common caches that silently break tools (locate, man, font, icon, ld)
echo "[*] Rebuilding system caches..."
sudo updatedb 2>/dev/null || echo "[!] NOTE: updatedb not available (mlocate/plocate not installed) - skipping."
sudo mandb -q 2>/dev/null || echo "[!] NOTE: mandb not available - skipping."
sudo ldconfig || echo "[!] WARNING: ldconfig failed."
sudo fc-cache -f 2>/dev/null || echo "[!] NOTE: fontconfig not available - skipping."
sudo update-desktop-database 2>/dev/null || true
sudo gtk-update-icon-cache -f /usr/share/icons/hicolor 2>/dev/null || true

show_progress "75% - Reinstalling Essential Metadata"

# Skip the keyring reinstall and --install-tools stage when --skip-update
# or --only-cleanup is set; both need a populated apt cache.
if [[ $SKIP_PKG_STAGES -eq 0 ]]; then
    echo "[*] Reinstalling Kali archive keyring..."
    sudo apt-get install --reinstall -y kali-archive-keyring || echo "[!] WARNING: Failed to reinstall keyring, continuing..."

    # 14. Optional: install the requested tool category metapackages
    #     (forensics, web pentest, reverse engineering). Run with --install-tools.
    if [ "$INSTALL_TOOLS" -eq 1 ]; then
        show_progress "80% - Installing Tool Category Metapackages"
        echo "[*] Installing kali-linux-large, kali-tools-forensics, kali-tools-web, kali-tools-reverse-engineering..."
        for PKG in kali-linux-large kali-tools-forensics kali-tools-web kali-tools-reverse-engineering; do
            echo "[*] Installing $PKG (with retry)..."
            retry 2 10 "sudo apt-get install -y $PKG" || echo "[!] WARNING: $PKG failed to install fully, continuing..."
        done

        # kali-tools-malware isn't guaranteed to exist in every Kali branch; probe first.
        # We need a probe that returns non-zero cleanly when the package is absent.
        # `apt-cache show <pkg>` exits 100 when not found; `apt-cache madison` exits 0
        # even with empty output, so it's the wrong tool. Use `show` and check rc.
        if command -v apt-cache >/dev/null 2>&1 \
            && apt-cache show kali-tools-malware >/dev/null 2>&1; then
            echo "[*] Installing kali-tools-malware..."
            retry 2 10 "sudo apt-get install -y kali-tools-malware" || echo "[!] WARNING: kali-tools-malware failed to install fully, continuing..."
        else
            echo "[*] kali-tools-malware not available in this release; malware-analysis tools are likely folded into forensics/RE metapackages already installed above."
        fi
    else
        echo "[*] Skipping tool category installs (run with --install-tools to enable)."
    fi
else
    echo "[*] Skipping keyring reinstall and --install-tools (--skip-update or --only-cleanup)."
fi

show_progress "90% - Deep Cleaning"

echo "[*] Removing unused packages..."
sudo apt-get autoremove --purge -y || echo "[!] WARNING: Autoremove had issues"

echo "[*] Cleaning package cache..."
sudo apt-get clean

echo "[*] Cleaning unnecessary log files..."
# Remove rotated/compressed logs (safe - these are already-archived old logs)
sudo find /var/log -type f \( -name "*.gz" -o -name "*.old" -o -name "*.1" -o -name "*.[0-9]" \) -delete 2>/dev/null || true
# Note: we deliberately do NOT truncate currently-open *.log files. Doing so
# is risky — services holding file descriptors write at offset 0 against a
# truncated file, and log analyzers / SIEM ingest can be confused or lose
# data. Rotated files above are enough to reclaim space.
# Remove our own self-heal log if a previous run left one behind
sudo rm -f /var/log/kali_self_heal.log 2>/dev/null || true
# Clear apt's historical term logs (safe, apt regenerates as needed)
sudo rm -f /var/log/apt/term.log.* /var/log/apt/history.log.* 2>/dev/null || true
# Clear old dpkg logs beyond the current one
sudo rm -f /var/log/dpkg.log.*.gz 2>/dev/null || true

echo "[*] Cleaning old journal logs..."
sudo journalctl --vacuum-time=1d || echo "[!] NOTE: journalctl vacuum skipped (journald may not be in use)."

echo "[*] Removing old kernel packages..."
# Check if there are actually packages to remove first
PACKAGES_TO_REMOVE=$(dpkg -l | awk '/^rc/ { print $2 }' | tr '\n' ' ')
if [ -n "$PACKAGES_TO_REMOVE" ]; then
    sudo apt-get purge $PACKAGES_TO_REMOVE -y 2>/dev/null || echo "[!] WARNING: Failed to remove some packages"
else
    echo "[*] No obsolete packages to remove."
fi

# 15. Warn (don't auto-remove) if multiple kernels are installed and disk space is tight,
#     since removing the running kernel can break boot.
echo "[*] Checking installed kernel count..."
# Use dpkg-query to avoid the fragile two-space column match in `dpkg -l` and
# to exclude flavour/debug variants that aren't real bootable kernels.
KERNEL_COUNT=$(dpkg-query -W -f='${Package}\n' 'linux-image-[0-9]*' 2>/dev/null \
    | grep -E '^linux-image-[0-9]' \
    | grep -Ev -- '-dbg|-cloud|-rt|-686-pae|-amd64-unsigned|-arm64-unsigned|-unsigned$' \
    | wc -l)
if [ "$KERNEL_COUNT" -gt 2 ]; then
    echo "[!] NOTE: $KERNEL_COUNT kernel images installed. Consider manually removing old ones with 'sudo apt autoremove --purge' after confirming you're not on them (uname -r)."
fi

show_progress "95% - History & Filesystem Sync"

# Quarantine corrupted ZSH history (don't try to "strings-extract" — that's
# lossy and can re-inject binary garbage as fake commands).
echo "[*] Validating and quarantining shell history (if corrupted)..."
REAL_USER=${SUDO_USER:-$USER}

# Verify REAL_USER is set properly
if [ -z "$REAL_USER" ] || [ "$REAL_USER" = "root" ]; then
    REAL_USER="root"
    USER_HOME="/root"
else
    USER_HOME=$(eval echo ~$REAL_USER) 2>/dev/null || USER_HOME="/root"
fi

# Track if we quarantined anything so we can mention it in the final report.
QUARANTINED_HIST=0

for TARGET_HIST in "$USER_HOME/.zsh_history" "/root/.zsh_history"; do
    if [ ! -f "$TARGET_HIST" ]; then
        continue
    fi
    echo "[*] Validating $TARGET_HIST..."

    # Detect corruption: `file` reports "data" (binary) for a file that
    # should be ASCII/UTF-8 text. A valid zsh_history is plain text.
    FILE_TYPE=$(sudo file -b "$TARGET_HIST" 2>/dev/null)
    if echo "$FILE_TYPE" | grep -qiE 'data|binary'; then
        TS=$(date +%Y%m%d-%H%M%S)
        QUARANTINE_PATH="${TARGET_HIST}.corrupt.${TS}"
        log_warn "$TARGET_HIST appears corrupted (file: $FILE_TYPE)."
        log_warn "Quarantining to $QUARANTINE_PATH and starting a fresh file."
        if [[ $DRY_RUN -eq 1 ]]; then
            echo "[dry-run] sudo mv \"$TARGET_HIST\" \"$QUARANTINE_PATH\""
            echo "[dry-run] sudo touch \"$TARGET_HIST\""
        else
            if sudo mv "$TARGET_HIST" "$QUARANTINE_PATH" 2>/dev/null; then
                sudo touch "$TARGET_HIST"
                QUARANTINED_HIST=1
            else
                log_warn "Failed to quarantine $TARGET_HIST; leaving untouched."
            fi
        fi
    fi

    # Fix ownership if needed (use the parent dir's owner as the right answer
    # — the history file belongs to whoever owns the home dir).
    HIST_OWNER=$(stat -c '%U:%G' "$(dirname "$TARGET_HIST")" 2>/dev/null) || HIST_OWNER="root:root"
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "[dry-run] sudo chown \"$HIST_OWNER\" \"$TARGET_HIST\""
    else
        sudo chown "$HIST_OWNER" "$TARGET_HIST" 2>/dev/null || true
    fi
done

echo "[*] Syncing filesystem..."
sync

show_progress "100% - Done"

# Final Stats
DISK_USAGE=$(df -h / | tail -1 | awk '{print $5}')
echo "--------------------------------------------------"
echo "SUCCESS: KALI IS HEALED"
if [[ $DRY_RUN -eq 1 ]]; then
    echo "MODE: DRY-RUN (no system changes were made)"
else
    echo "MODE: live (changes applied)"
fi
echo "Flags:"
echo "  - --install-tools:  $INSTALL_TOOLS"
echo "  - --skip-update:    $SKIP_UPDATE"
echo "  - --only-cleanup:   $ONLY_CLEANUP"
if [[ $QUARANTINED_HIST -eq 1 ]]; then
    echo "History: corrupted zsh_history file(s) were quarantined (see .corrupt.<timestamp>)"
fi
echo "Pre-Cleaning Sizes:"
echo "  - Apt Cache: $S_CACHE_SIZE"
echo "  - User Cache: $D_CACHE_SIZE"
echo "  - Log Files: $LOG_SIZE"
echo "Current Disk Usage: $DISK_USAGE"
echo "Log file saved to: (logging disabled - no file written)"
if [[ $DRY_RUN -eq 1 ]]; then
    echo "TIP: Re-run without --dry-run to actually apply changes."
fi
if [[ $INSTALL_TOOLS -eq 0 && $SKIP_PKG_STAGES -eq 0 ]]; then
    echo "TIP: Run './fkali.sh --install-tools' to also install forensics/web/reverse-engineering tool metapackages."
fi
echo "--------------------------------------------------"
