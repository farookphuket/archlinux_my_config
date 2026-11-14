#!/usr/bin/env bash
# Shared Shell Configuration Patch v3
# This script modifies exactly three existing files and creates exactly two files.
# It does not run until the user types APPLY after reviewing the full diff.

set -Eeuo pipefail
umask 077

readonly HOME_EXPECTED="/home/farook"
readonly CONFIG_DIR="$HOME_EXPECTED/.config/shell"
readonly BACKUP_ROOT="$HOME_EXPECTED/Backups/shell-config"

declare -A EXPECTED_HASH=(
    [".bashrc"]="3b9277baf81a2546b1458fb58cd0900cf859b3ebff35721f3b2272d117b42e47"
    [".bash_profile"]="f38a70eb38cffff8efafb0a9cc9ff0e83c9fa7e41ac79209db22e9b3ed89705a"
    [".zshrc"]="7598a4997f96b0af562daee81af6b49ffb6030b5f07ee73c513b62923fe2dc96"
)

declare -a MODIFY_FILES=(
    ".bashrc"
    ".bash_profile"
    ".zshrc"
)

declare -a CREATE_FILES=(
    ".config/shell/common.sh"
    ".zlogin"
)

declare -a ALL_FILES=(
    ".config/shell/common.sh"
    ".bashrc"
    ".bash_profile"
    ".zshrc"
    ".zlogin"
)

declare -A PATCH_HASH=()
declare -A CHANGED=()
declare -A CREATED=()

STAGE_DIR=""
BACKUP_DIR=""
INSTALL_STARTED=0
INSTALL_COMPLETED=0
CONFIG_DIR_CREATED=0
SHELL_DIR_CREATED=0
ROLLBACK_RUNNING=0

TIMESTAMP="$(date '+%Y%m%d-%H%M%S')"

section() {
    printf '\n'
    printf '%s\n' '============================================================'
    printf ' %s\n' "$1"
    printf '%s\n' '============================================================'
}

fail() {
    printf '\n[ERROR] %s\n' "$1" >&2
    exit 1
}

sha256() {
    sha256sum "$1" | awk '{print $1}'
}

cleanup() {
    if [[ -n "$STAGE_DIR" && -d "$STAGE_DIR" ]]; then
        case "$STAGE_DIR" in
            "$HOME_EXPECTED"/.shell-config-stage.*)
                rm -rf -- "$STAGE_DIR"
                ;;
            *)
                printf '[WARNING] Refusing unexpected stage cleanup path.\n' >&2
                ;;
        esac
    fi
}

# Verify a directory path without following symlinks in any component.
check_directory_chain() {
    local path="$1"
    local current="/"
    local component
    local rest="${path#/}"

    while [[ -n "$rest" ]]; do
        component="${rest%%/*}"
        if [[ "$rest" == */* ]]; then
            rest="${rest#*/}"
        else
            rest=""
        fi

        [[ -n "$component" ]] || continue
        current="${current%/}/$component"

        if [[ -L "$current" ]]; then
            fail "Directory component is a symbolic link: $current"
        fi

        if [[ -e "$current" && ! -d "$current" ]]; then
            fail "Path component exists but is not a directory: $current"
        fi
    done
}

# Replace a file atomically using a temporary file in the target directory.
atomic_install() {
    local source_file="$1"
    local target_file="$2"
    local mode="$3"
    local target_dir
    local temp_file

    target_dir="$(dirname "$target_file")"
    temp_file="$(mktemp "$target_dir/.shell-patch.XXXXXX")"

    if ! install -m "$mode" "$source_file" "$temp_file"; then
        rm -f -- "$temp_file"
        return 1
    fi

    if ! mv -fT -- "$temp_file" "$target_file"; then
        rm -f -- "$temp_file"
        return 1
    fi
}

rollback() {
    local file
    local target
    local current_hash
    local backup_file
    local temp_file
    local mode

    [[ "$ROLLBACK_RUNNING" -eq 0 ]] || return 0
    ROLLBACK_RUNNING=1

    printf '\n'
    printf '%s\n' '============================================================'
    printf '%s\n' ' ROLLBACK'
    printf '%s\n' '============================================================'

    # Restore only original files whose replacement completed and still matches
    # the exact patch hash. Never overwrite a file changed by someone else.
    for file in "${MODIFY_FILES[@]}"; do
        [[ "${CHANGED[$file]:-0}" -eq 1 ]] || continue

        target="$HOME_EXPECTED/$file"
        backup_file="$BACKUP_DIR/$file"

        if [[ ! -f "$target" || -L "$target" || ! -f "$backup_file" ]]; then
            printf '[WARNING] Cannot safely restore %s\n' "$file"
            continue
        fi

        current_hash="$(sha256 "$target")"
        if [[ "$current_hash" != "${PATCH_HASH[$file]}" ]]; then
            printf '[SKIPPED] %s changed after installation; preserving it.\n' "$file"
            continue
        fi

        mode="$(stat -c '%a' "$backup_file")"
        temp_file="$(mktemp "$(dirname "$target")/.shell-rollback.XXXXXX")"

        if cp -p -- "$backup_file" "$temp_file" &&
           [[ "$(sha256 "$temp_file")" == "${EXPECTED_HASH[$file]}" ]] &&
           chmod "$mode" "$temp_file" &&
           mv -fT -- "$temp_file" "$target"; then
            printf '[RESTORED] %s\n' "$file"
        else
            rm -f -- "$temp_file"
            printf '[ERROR] Restore failed: %s\n' "$file" >&2
        fi
    done

    # Remove only new files that this script successfully created and whose
    # contents still match the exact patch hash.
    for file in "${CREATE_FILES[@]}"; do
        [[ "${CREATED[$file]:-0}" -eq 1 ]] || continue

        target="$HOME_EXPECTED/$file"
        if [[ ! -f "$target" || -L "$target" ]]; then
            continue
        fi

        current_hash="$(sha256 "$target")"
        if [[ "$current_hash" == "${PATCH_HASH[$file]}" ]]; then
            rm -f -- "$target"
            printf '[REMOVED] %s\n' "$file"
        else
            printf '[SKIPPED] %s changed after installation; preserving it.\n' "$file"
        fi
    done

    if [[ "$SHELL_DIR_CREATED" -eq 1 ]]; then
        rmdir "$CONFIG_DIR" 2>/dev/null || true
    fi

    if [[ "$CONFIG_DIR_CREATED" -eq 1 ]]; then
        rmdir "$HOME_EXPECTED/.config" 2>/dev/null || true
    fi

    ROLLBACK_RUNNING=0
}

on_exit() {
    local status=$?
    trap - EXIT

    if [[ "$status" -ne 0 &&
          "$INSTALL_STARTED" -eq 1 &&
          "$INSTALL_COMPLETED" -eq 0 ]]; then
        rollback || printf '[ERROR] Rollback encountered an error.\n' >&2
    fi

    cleanup
    exit "$status"
}
trap on_exit EXIT

# ---------------------------------------------------------------------------
# 1. PREFLIGHT
# ---------------------------------------------------------------------------

section "1. PREFLIGHT"

[[ "$HOME" == "$HOME_EXPECTED" ]] || fail "Unexpected HOME directory."
[[ "$(id -u)" -ne 0 ]] || fail "Do not run this script as root."
[[ -d "$HOME_EXPECTED" ]] || fail "Home directory not found."

for cmd in \
    bash zsh sha256sum awk date id diff install stat mktemp mv cp \
    chmod mkdir rmdir dirname rm cat
do
    command -v "$cmd" >/dev/null 2>&1 || fail "Required command missing: $cmd"
done

for file in "${MODIFY_FILES[@]}"; do
    target="$HOME_EXPECTED/$file"
    [[ -f "$target" ]] || fail "Missing target: $file"
    [[ ! -L "$target" ]] || fail "Symbolic link refused: $file"

    current="$(sha256 "$target")"
    expected="${EXPECTED_HASH[$file]}"

    printf '\n%s\n' "$file"
    printf 'Expected: %s\n' "$expected"
    printf 'Current:  %s\n' "$current"
    [[ "$current" == "$expected" ]] || fail "Hash mismatch: $file"
done

check_directory_chain "$HOME_EXPECTED/.config"
check_directory_chain "$CONFIG_DIR"
check_directory_chain "$BACKUP_ROOT"

for file in "${CREATE_FILES[@]}"; do
    target="$HOME_EXPECTED/$file"
    [[ ! -e "$target" && ! -L "$target" ]] || fail "New-file target already exists: $file"
done

BACKUP_DIR="$BACKUP_ROOT/$TIMESTAMP"
[[ ! -e "$BACKUP_DIR" && ! -L "$BACKUP_DIR" ]] || fail "Backup directory already exists."

printf '\n[PASS] Preflight completed.\n'

# ---------------------------------------------------------------------------
# 2. PREPARE STAGING FILES
# ---------------------------------------------------------------------------

section "2. PREPARE STAGING FILES"

STAGE_DIR="$(mktemp -d "$HOME_EXPECTED/.shell-config-stage.XXXXXX")"
mkdir -p "$STAGE_DIR/.config/shell"

cat > "$STAGE_DIR/.config/shell/common.sh" <<'COMMON'
# ============================================
# Shared Configuration for Bash and Zsh
# ============================================

export EDITOR="nvim"
export VISUAL="nvim"
export SUDO_EDITOR="nvim"
export LESS="-R -i"

# Load the existing POSIX-compatible local environment.
if [ -f "$HOME/.local/bin/env" ]; then
    . "$HOME/.local/bin/env"
fi

# Composer global binaries; do not duplicate PATH entries.
if command -v composer >/dev/null 2>&1; then
    COMPOSER_BIN_DIR="$(composer global config bin-dir --absolute 2>/dev/null)"
    if [ -n "$COMPOSER_BIN_DIR" ]; then
        case ":$PATH:" in
            *":$COMPOSER_BIN_DIR:"*) ;;
            *) export PATH="$PATH:$COMPOSER_BIN_DIR" ;;
        esac
    fi
fi

# Preserve system administration paths without duplicates.
for SYSTEM_PATH in /sbin /usr/sbin; do
    case ":$PATH:" in
        *":$SYSTEM_PATH:"*) ;;
        *) export PATH="$PATH:$SYSTEM_PATH" ;;
    esac
done

# Keep an existing system-provided value; supply a fallback only if absent.
if [ -z "${XDG_RUNTIME_DIR:-}" ]; then
    export XDG_RUNTIME_DIR="/run/user/$(id -u)"
fi

# Shared CLI aliases.
alias ls='eza -l --icons'
alias ll='eza -la --icons'
alias la='eza -a --icons'
alias l='eza -CF --icons'
alias tree='eza --tree --icons'
alias cat='bat'

# Utilities.
alias cl='clear'
alias vi='nvim'
alias syu='sudo pacman -Syu'

# Laravel and PHP.
alias ptinker='php artisan tinker'
alias pseed='php artisan db:seed'
alias pmifresh='php artisan migrate:fresh'
alias proute='php artisan route:list'
alias pwatch='npm run watch'

# Desktop and system.
alias kbr='sh "$HOME/.config/dwm/custom_script/set_kb.sh"'
alias resize='killall VBoxClient && VBoxClient-all'

# Web development.
alias nnet='cd /srv/http && nautilus .'
alias tnet='cd /srv/http && tmux'

# Shared cd: change directory first, then list its contents.
cd() {
    if [ "$#" -eq 0 ]; then
        builtin cd "$HOME" || return
    else
        builtin cd "$@" || return
    fi

    command eza -lh --icons
}
COMMON

cat > "$STAGE_DIR/.bashrc" <<'BASHRC'
# ============================================
# Bash Interactive Configuration
# ============================================

[[ $- == *i* ]] || return

# History.
HISTCONTROL=ignoreboth
HISTSIZE=5000
HISTFILESIZE=10000
shopt -s histappend
shopt -s checkwinsize

# Vi editing mode.
set -o vi

# GNU dircolors for tools other than ls (ls is provided by eza).
if [[ -x /usr/bin/dircolors ]]; then
    if [[ -r "$HOME/.dircolors" ]]; then
        eval "$(dircolors -b "$HOME/.dircolors")"
    else
        eval "$(dircolors -b)"
    fi

    alias dir='dir --color=auto'
    alias vdir='vdir --color=auto'
    alias grep='grep --color=auto'
    alias fgrep='fgrep --color=auto'
    alias egrep='egrep --color=auto'
fi

# Preserve optional user aliases, then apply shared aliases.
if [[ -f "$HOME/.bash_aliases" ]]; then
    source "$HOME/.bash_aliases"
fi

if [[ -f "$HOME/.config/shell/common.sh" ]]; then
    source "$HOME/.config/shell/common.sh"
fi

# Root-aware colored prompt.
red='\[\e[0;31m\]'
CYAN='\[\e[1;36m\]'
GREEN='\[\e[1;32m\]'
PURPLE='\[\e[1;35m\]'
nc='\[\e[0m\]'

if [[ "$EUID" -eq 0 ]]; then
    PS1="$red\u$nc@$red\H$nc:$CYAN\w$nc\\n$red#$nc "
else
    PS1="$PURPLE\u$nc@$CYAN\H$nc:$GREEN\w$nc\\n$GREEN\$$nc "
fi

case "$TERM" in
    xterm*|rxvt*)
        PS1="\[\e]0;\u@\h: \w\a\]$PS1"
        ;;
esac

# Bash completion.
if [[ -f /etc/bash_completion ]]; then
    source /etc/bash_completion
fi
BASHRC

cat > "$STAGE_DIR/.bash_profile" <<'BASHPROFILE'
# ============================================
# Bash Login Configuration
# ============================================

if [[ -f "$HOME/.bashrc" ]]; then
    source "$HOME/.bashrc"
fi

# Keep the local environment available to non-interactive login shells too.
# This is safe after .bashrc because ~/.local/bin/env avoids duplicate PATH entries.
if [[ -f "$HOME/.local/bin/env" ]]; then
    source "$HOME/.local/bin/env"
fi

# Fastfetch only for interactive login shells.
if [[ $- == *i* ]] && command -v fastfetch >/dev/null 2>&1; then
    fastfetch
fi
BASHPROFILE

cat > "$STAGE_DIR/.zshrc" <<'ZSHRC'
# ============================================
# Zsh Interactive Configuration
# ============================================

# Powerlevel10k instant prompt.
if [[ -r "${XDG_CACHE_HOME:-$HOME/.cache}/p10k-instant-prompt-${(%):-%n}.zsh" ]]; then
    source "${XDG_CACHE_HOME:-$HOME/.cache}/p10k-instant-prompt-${(%):-%n}.zsh"
fi

# Preserve Manjaro Zsh configuration.
export USE_POWERLINE="true"

if [[ -f /usr/share/zsh/manjaro-zsh-config ]]; then
    source /usr/share/zsh/manjaro-zsh-config
fi

if [[ -f /usr/share/zsh/manjaro-zsh-prompt ]]; then
    source /usr/share/zsh/manjaro-zsh-prompt
fi

# Shared configuration.
if [[ -f "$HOME/.config/shell/common.sh" ]]; then
    source "$HOME/.config/shell/common.sh"
fi

# Preserve the existing plugin configuration.
ZSH_AUTOSUGGEST_HIGHLIGHT_STYLE="fg=white,bg=black,bold,underline"
plugins=(git zsh-syntax-highlighting zsh-autosuggestions)

# Vi editing mode.
bindkey -v

# History menu.
autoload -Uz history-beginning-search-menu
zle -N history-beginning-search-menu
bindkey '^X^X' history-beginning-search-menu

# Powerlevel10k theme.
if [[ -f /usr/share/zsh-theme-powerlevel10k/powerlevel10k.zsh-theme ]]; then
    source /usr/share/zsh-theme-powerlevel10k/powerlevel10k.zsh-theme
fi

typeset -g POWERLEVEL9K_INSTANT_PROMPT=quiet

if [[ -f "$HOME/.p10k.zsh" ]]; then
    source "$HOME/.p10k.zsh"
fi
ZSHRC

cat > "$STAGE_DIR/.zlogin" <<'ZLOGIN'
# ============================================
# Zsh Login Configuration
# ============================================

# Fastfetch only for interactive login shells.
if [[ -o interactive ]] && (( $+commands[fastfetch] )); then
    fastfetch
fi
ZLOGIN

chmod 644 \
    "$STAGE_DIR/.config/shell/common.sh" \
    "$STAGE_DIR/.bashrc" \
    "$STAGE_DIR/.bash_profile" \
    "$STAGE_DIR/.zshrc" \
    "$STAGE_DIR/.zlogin"

# ---------------------------------------------------------------------------
# 3. SYNTAX VALIDATION AND PATCH HASHES
# ---------------------------------------------------------------------------

section "3. SYNTAX VALIDATION"

bash -n "$STAGE_DIR/.config/shell/common.sh"
bash -n "$STAGE_DIR/.bashrc"
bash -n "$STAGE_DIR/.bash_profile"

zsh -n "$STAGE_DIR/.config/shell/common.sh"
zsh -n "$STAGE_DIR/.zshrc"
zsh -n "$STAGE_DIR/.zlogin"

printf '\n[PASS] Bash syntax.\n'
printf '[PASS] Zsh syntax.\n'

for file in "${ALL_FILES[@]}"; do
    PATCH_HASH[$file]="$(sha256 "$STAGE_DIR/$file")"
done

# ---------------------------------------------------------------------------
# 4. FULL DIFF
# ---------------------------------------------------------------------------

section "4. FULL DIFF PREVIEW"

for file in "${ALL_FILES[@]}"; do
    printf '\n--- DIFF: %s ---\n' "$file"

    if [[ -f "$HOME_EXPECTED/$file" ]]; then
        diff -u \
            --label "original/$file" \
            --label "patched/$file" \
            "$HOME_EXPECTED/$file" \
            "$STAGE_DIR/$file" || {
                status=$?
                [[ "$status" -eq 1 ]] || fail "Diff failed: $file"
            }
    else
        diff -u \
            --label "/dev/null" \
            --label "new/$file" \
            /dev/null \
            "$STAGE_DIR/$file" || {
                status=$?
                [[ "$status" -eq 1 ]] || fail "Diff failed: $file"
            }
    fi
done

# ---------------------------------------------------------------------------
# 5. EXPLICIT USER CONFIRMATION
# ---------------------------------------------------------------------------

section "5. INSTALL CONFIRMATION"

printf '%s\n' "MODIFY: ~/.bashrc"
printf '%s\n' "MODIFY: ~/.bash_profile"
printf '%s\n' "MODIFY: ~/.zshrc"
printf '%s\n' "CREATE: ~/.config/shell/common.sh"
printf '%s\n' "CREATE: ~/.zlogin"
printf '\nType APPLY to continue: '

IFS= read -r confirmation
[[ "$confirmation" == "APPLY" ]] || fail "Installation cancelled by user."

# ---------------------------------------------------------------------------
# 6. FINAL PREFLIGHT BEFORE BACKUP
# ---------------------------------------------------------------------------

section "6. FINAL PREFLIGHT"

for file in "${MODIFY_FILES[@]}"; do
    current="$(sha256 "$HOME_EXPECTED/$file")"
    [[ "$current" == "${EXPECTED_HASH[$file]}" ]] ||
        fail "Original file changed before installation: $file"
done

for file in "${CREATE_FILES[@]}"; do
    target="$HOME_EXPECTED/$file"
    [[ ! -e "$target" && ! -L "$target" ]] ||
        fail "New-file target appeared before installation: $file"
done

check_directory_chain "$HOME_EXPECTED/.config"
check_directory_chain "$CONFIG_DIR"
check_directory_chain "$BACKUP_ROOT"

# ---------------------------------------------------------------------------
# 7. VERIFIED BACKUP
# ---------------------------------------------------------------------------

section "7. VERIFIED BACKUP"

mkdir -p "$BACKUP_ROOT"
mkdir "$BACKUP_DIR"

for file in "${MODIFY_FILES[@]}"; do
    cp -p -- "$HOME_EXPECTED/$file" "$BACKUP_DIR/$file"
    backup_hash="$(sha256 "$BACKUP_DIR/$file")"

    [[ "$backup_hash" == "${EXPECTED_HASH[$file]}" ]] ||
        fail "Backup hash mismatch: $file"

    printf '[BACKUP VERIFIED] %s\n' "$file"
done

(
    cd "$BACKUP_DIR"
    sha256sum .bashrc .bash_profile .zshrc > manifest.sha256
    sha256sum -c manifest.sha256
)

printf '\nBackup directory: %s\n' "$BACKUP_DIR"

# ---------------------------------------------------------------------------
# 8. INSTALL
# ---------------------------------------------------------------------------

section "8. INSTALL"

INSTALL_STARTED=1

if [[ ! -d "$HOME_EXPECTED/.config" ]]; then
    mkdir "$HOME_EXPECTED/.config"
    CONFIG_DIR_CREATED=1
fi

if [[ ! -d "$CONFIG_DIR" ]]; then
    mkdir "$CONFIG_DIR"
    SHELL_DIR_CREATED=1
fi

# Set rollback intent before each replacement. If atomic_install fails before
# replacing the target, rollback will compare the target hash and leave it alone.
for file in "${MODIFY_FILES[@]}"; do
    target="$HOME_EXPECTED/$file"
    mode="$(stat -c '%a' "$target")"

    CHANGED[$file]=1
    atomic_install "$STAGE_DIR/$file" "$target" "$mode"

    printf '[UPDATED] %s\n' "$file"
done

for file in "${CREATE_FILES[@]}"; do
    target="$HOME_EXPECTED/$file"

    [[ ! -e "$target" && ! -L "$target" ]] ||
        fail "New-file target unexpectedly exists: $file"

    CREATED[$file]=1
    atomic_install "$STAGE_DIR/$file" "$target" "644"

    printf '[CREATED] %s\n' "$file"
done

# ---------------------------------------------------------------------------
# 9. POST-INSTALL VERIFICATION
# ---------------------------------------------------------------------------

section "9. POST-INSTALL VERIFICATION"

for file in "${ALL_FILES[@]}"; do
    target="$HOME_EXPECTED/$file"

    [[ -f "$target" && ! -L "$target" ]] ||
        fail "Installed file missing or invalid: $file"

    current="$(sha256 "$target")"
    expected="${PATCH_HASH[$file]}"

    printf '\n%s\n' "$file"
    printf 'Expected: %s\n' "$expected"
    printf 'Current:  %s\n' "$current"

    [[ "$current" == "$expected" ]] ||
        fail "Post-install hash mismatch: $file"
done

bash -n "$HOME_EXPECTED/.config/shell/common.sh"
bash -n "$HOME_EXPECTED/.bashrc"
bash -n "$HOME_EXPECTED/.bash_profile"

zsh -n "$HOME_EXPECTED/.config/shell/common.sh"
zsh -n "$HOME_EXPECTED/.zshrc"
zsh -n "$HOME_EXPECTED/.zlogin"

INSTALL_COMPLETED=1

# ---------------------------------------------------------------------------
# 10. COMPLETE
# ---------------------------------------------------------------------------

section "10. COMPLETE"

printf '%s\n' "Shared Shell Configuration Patch v3 completed."
printf 'Backup: %s\n' "$BACKUP_DIR"
printf '\n'
printf '%s\n' "[PASS] Preflight"
printf '%s\n' "[PASS] Original SHA-256 verification"
printf '%s\n' "[PASS] Backup SHA-256 verification"
printf '%s\n' "[PASS] Bash syntax"
printf '%s\n' "[PASS] Zsh syntax"
printf '%s\n' "[PASS] Atomic installation"
printf '%s\n' "[PASS] Post-install SHA-256 verification"
printf '%s\n' "No shell was restarted."
printf '%s\n' "No package was installed."
printf '%s\n' "No Git operation was performed."
printf '%s\n' "No database or Docker operation was performed."
