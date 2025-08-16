#!/bin/sh

# Set shell options based on shell type
if [ -n "$BASH_VERSION" ]; then
    set -euo pipefail
else
    set -eu
fi

# Script metadata
readonly SCRIPT_NAME="wazuh-sca-automation.sh"
readonly SCRIPT_VERSION="1.0.0"

# Default configuration
LOG_LEVEL=${LOG_LEVEL:-INFO}
SCAN_ONLY=false
FIX_ONLY=false
DRY_RUN=false
POLICY_FILE=""
INTERACTIVE=${INTERACTIVE:-true}
FIXES_APPLIED=0
TESTS_PASSED=0
TESTS_FAILED=0

# Determine OS-specific paths and settings
case "$(uname)" in
    "Linux") 
        BIN_DIR="/var/ossec/bin"
        LOG_DIR="/var/ossec/logs"
        BACKUP_DIR="/var/ossec/backups/wazuh-sca"
        OSSEC_CONF_PATH="/var/ossec/etc/ossec.conf"
        SCA_POLICIES_DIR="/var/ossec/ruleset/sca"
        WAZUH_CONTROL="/var/ossec/bin/wazuh-control"
        OS_TYPE="linux"
        ;;
    "Darwin") 
        BIN_DIR="/Library/Ossec/bin"
        LOG_DIR="/Library/Ossec/logs"
        BACKUP_DIR="/Library/Ossec/backups/wazuh-sca"
        OSSEC_CONF_PATH="/Library/Ossec/etc/ossec.conf"
        SCA_POLICIES_DIR="/Library/Ossec/ruleset/sca"
        WAZUH_CONTROL="/Library/Ossec/bin/wazuh-control"
        OS_TYPE="macos"
        ;;
    *) 
        error_exit "Unsupported operating system: $(uname)" 
        ;;
esac

# Configuration files
readonly LOG_FILE="${LOG_DIR}/sca-automation-$(date +%Y%m%d-%H%M%S).log"

# Define text formatting
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[1;34m'
BOLD='\033[1m'
NORMAL='\033[0m'

#######################################
# Logging functions
#######################################

# Function for logging with timestamp
log() {
    local LEVEL="$1"
    shift
    local MESSAGE="$*"
    local TIMESTAMP
    TIMESTAMP=$(date +"%Y-%m-%d %H:%M:%S")
    
    # Check if we should log this level
    case "${LOG_LEVEL}" in
        "DEBUG") [ "$LEVEL" = "DEBUG" ] || [ "$LEVEL" = "INFO" ] || [ "$LEVEL" = "WARNING" ] || [ "$LEVEL" = "ERROR" ] || return 0 ;;
        "INFO")  [ "$LEVEL" = "INFO" ] || [ "$LEVEL" = "WARNING" ] || [ "$LEVEL" = "ERROR" ] || return 0 ;;
        "WARNING") [ "$LEVEL" = "WARNING" ] || [ "$LEVEL" = "ERROR" ] || return 0 ;;
        "ERROR") [ "$LEVEL" = "ERROR" ] || return 0 ;;
    esac
    
    # Log to file if directory exists and is writable
    if [ -d "$(dirname "$LOG_FILE")" ] && [ -w "$(dirname "$LOG_FILE")" ]; then
        echo "${TIMESTAMP} ${LEVEL} ${MESSAGE}" >> "$LOG_FILE"
    fi
    
    # Log to stdout with color
    echo -e "${TIMESTAMP} ${LEVEL} ${MESSAGE}"
}

# Logging helpers
info_message() {
    log "${BLUE}${BOLD}[INFO]${NORMAL}" "$*"
}

warn_message() {
    log "${YELLOW}${BOLD}[WARNING]${NORMAL}" "$*"
}

error_message() {
    log "${RED}${BOLD}[ERROR]${NORMAL}" "$*"
}

success_message() {
    log "${GREEN}${BOLD}[SUCCESS]${NORMAL}" "$*"
}

debug_message() {
    log "${BLUE}[DEBUG]${NORMAL}" "$*"
}

print_step() {
    log "${BLUE}${BOLD}[STEP]${NORMAL}" "$1: $2"
}

#######################################
# Utility functions
#######################################

# Exit script with an error message
error_exit() {
    error_message "$1"
    cleanup_and_exit 1
}

# Check if a command exists
command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# Ensure root privileges, either directly or through sudo
maybe_sudo() {
    if [ "$(id -u)" -ne 0 ]; then
        if command_exists sudo; then
            sudo "$@"
        else
            error_message "This script requires root privileges. Please run with sudo or as root."
            exit 1
        fi
    else
        "$@"
    fi
}

# Cross-platform sed wrapper
sed_alternative() {
    if command_exists gsed; then
        maybe_sudo gsed "$@"
    else
        maybe_sudo sed "$@"
    fi
}

# Cleanup function called on exit
cleanup_and_exit() {
    local exit_code=${1:-0}
    
    info_message "Cleaning up and generating summary..."
    
    # Generate summary report
    if [ -d "$(dirname "$LOG_FILE")" ] && [ -w "$(dirname "$LOG_FILE")" ]; then
        cat << EOF >> "$LOG_FILE"

=== EXECUTION SUMMARY ===
Script: $SCRIPT_NAME v$SCRIPT_VERSION
End Time: $(date '+%Y-%m-%d %H:%M:%S')
Fixes Applied: $FIXES_APPLIED
Tests Passed: $TESTS_PASSED
Tests Failed: $TESTS_FAILED
Exit Code: $exit_code
========================
EOF
    fi
    
    info_message "=== EXECUTION COMPLETE ==="
    info_message "Fixes Applied: $FIXES_APPLIED"
    info_message "Tests Passed: $TESTS_PASSED"
    info_message "Tests Failed: $TESTS_FAILED"
    
    if [ -f "$LOG_FILE" ]; then
        info_message "Log file: $LOG_FILE"
    fi
    
    exit $exit_code
}

# Set up trap for cleanup
trap 'cleanup_and_exit $?' EXIT INT TERM

# Check if Wazuh is installed
check_wazuh_installed() {
    if [ ! -x "$WAZUH_CONTROL" ]; then
        error_exit "Wazuh agent control binary not found or not executable at $WAZUH_CONTROL."
    fi

    # Try to get a response from wazuh-control
    if ! "$WAZUH_CONTROL" status >/dev/null 2>&1; then
        error_exit "Wazuh control binary found, but not responding as expected."
    fi

    info_message "Wazuh installation verified at $WAZUH_CONTROL"
}

# Create necessary directories
create_directories() {
    local dirs="$LOG_DIR $BACKUP_DIR"
    
    for dir in $dirs; do
        if ! maybe_sudo [ -d "$dir" ]; then
            if [ "$DRY_RUN" = "true" ]; then
                info_message "[DRY RUN] Would create directory: $dir"
            else
                maybe_sudo mkdir -p "$dir" || error_exit "Failed to create directory: $dir"
                info_message "Created directory: $dir"
            fi
        fi
    done
}

# Backup a file before modification
backup_file() {
    local file="$1"
    local backup_name
    backup_name="$(basename "$file").$(date +%Y%m%d-%H%M%S)"
    local backup_path="$BACKUP_DIR/$backup_name"
    
    if maybe_sudo [ -f "$file" ]; then
        if [ "$DRY_RUN" = "true" ]; then
            info_message "[DRY RUN] Would backup $file to $backup_path"
        else
            maybe_sudo cp "$file" "$backup_path" || error_exit "Failed to backup $file"
            debug_message "Backed up $file to $backup_path"
        fi
    fi
}

#######################################
# SCA Policy Detection and Selection
#######################################

# Get Linux OS version information
get_linux_version() {
    if [ -f "/etc/os-release" ]; then
        . /etc/os-release
        case "$ID" in
            "ubuntu")
                echo "$VERSION_ID"
                ;;
            "centos"|"rhel"|"rocky")
                echo "$VERSION_ID" | cut -d'.' -f1
                ;;
            "debian")
                echo "$VERSION_ID"
                ;;
            *)
                echo "unknown"
                ;;
        esac
    else
        echo "unknown"
    fi
}

# Detect the appropriate SCA policy for the current system
detect_sca_policy() {
    local policy_file=""
    local detected_version=""
    
    case "$OS_TYPE" in
        "linux")
            detected_version=$(get_linux_version)
            
            # Detect Linux distribution
            if [ -f "/etc/os-release" ]; then
                . /etc/os-release
                case "$ID" in
                    "ubuntu")
                        # Transform version (e.g., 24.04 -> 24-04)
                        local formatted_version
                        formatted_version=$(echo "$detected_version" | tr '.' '-')
                        # Try to match Ubuntu version
                        if [ -f "$SCA_POLICIES_DIR/cis_ubuntu${formatted_version}.yml" ]; then
                            policy_file="$SCA_POLICIES_DIR/cis_ubuntu${formatted_version}.yml"
                        elif [ -f "$SCA_POLICIES_DIR/cis_ubuntu20-04.yml" ]; then
                            policy_file="$SCA_POLICIES_DIR/cis_ubuntu20-04.yml"
                            if [ "$detected_version" != "20.04" ]; then
                                warn_message "No SCA policy found for Ubuntu $detected_version. Using Ubuntu 20.04 policy instead."
                                warn_message "Version mismatch detected - results may not be accurate for your system version."
                            fi
                        else
                            error_exit "No Ubuntu SCA policy found in $SCA_POLICIES_DIR"
                        fi
                        ;;
                    "debian")
                        # Try to match Debian version (integer version, e.g., 12)
                        local major_version
                        major_version=$(echo "$detected_version" | cut -d'.' -f1)
                        if [ -f "$SCA_POLICIES_DIR/cis_debian${major_version}.yml" ]; then
                            policy_file="$SCA_POLICIES_DIR/cis_debian${major_version}.yml"
                        elif [ -f "$SCA_POLICIES_DIR/cis_debian10.yml" ]; then
                            policy_file="$SCA_POLICIES_DIR/cis_debian10.yml"
                            if [ "$major_version" != "10" ]; then
                                warn_message "No SCA policy found for Debian $detected_version. Using Debian 10 policy instead."
                                warn_message "Version mismatch detected - results may not be accurate for your system version."
                            fi
                        else
                            error_exit "No Debian SCA policy found in $SCA_POLICIES_DIR"
                        fi
                        ;;
                    "centos"|"rhel")
                        # Try to match RHEL/CentOS version (integer version, e.g., 8)
                        local major_version
                        major_version=$(echo "$detected_version" | cut -d'.' -f1)
                        if [ -f "$SCA_POLICIES_DIR/cis_${ID}${major_version}_linux.yml" ]; then
                            policy_file="$SCA_POLICIES_DIR/cis_${ID}${major_version}_linux.yml"
                        elif [ -f "$SCA_POLICIES_DIR/cis_rhel8_linux.yml" ]; then
                            policy_file="$SCA_POLICIES_DIR/cis_rhel8_linux.yml"
                            if [ "$major_version" != "8" ]; then
                                warn_message "No SCA policy found for $ID $detected_version. Using RHEL 8 policy instead."
                                warn_message "Version mismatch detected - results may not be accurate for your system version."
                            fi
                        else
                            error_exit "No RHEL/CentOS SCA policy found in $SCA_POLICIES_DIR"
                        fi
                        ;;
                    *)
                        # Try generic Linux policy
                        policy_file="$SCA_POLICIES_DIR/sca_distro_independent_linux.yml"
                        if [ -f "$policy_file" ]; then
                            warn_message "Unsupported Linux distribution: $ID. Using distribution-independent Linux policy."
                            warn_message "Results may not be accurate for your system."
                        else
                            error_exit "No distribution-independent Linux SCA policy found in $SCA_POLICIES_DIR"
                        fi
                        ;;
                esac
            else
                error_exit "Cannot detect Linux distribution - /etc/os-release not found"
            fi
            ;;
        *)
            error_exit "Unsupported OS type: $OS_TYPE"
            ;;
    esac
    
    if [ -n "$policy_file" ] && [ -f "$policy_file" ]; then
        info_message "Detected system: $OS_TYPE $([ "$detected_version" != "unknown" ] && echo "$detected_version")"
        echo "$policy_file"
    else
        error_exit "No suitable SCA policy found for this system"
    fi
}

#######################################
# SCA Policy Parsing Functions
#######################################

# Check if yq is available and install if needed
check_yq_availability() {
    if ! command_exists yq; then
        error_message "yq (YAML parser) is not installed. Please install yq first:"
        error_message "  - On Ubuntu/Debian: sudo apt install yq"
        error_message "  - On RHEL/CentOS: sudo yum install yq or sudo dnf install yq"
        error_message "  - On macOS: brew install yq"
        error_message "  - Or download from: https://github.com/mikefarah/yq/releases"
        error_exit "yq is required for parsing YAML SCA policy files"
    fi
}

# Parse YAML SCA policy file using yq
parse_sca_policy() {
    local policy_file="$1"
    local temp_file="/tmp/sca_checks_$$.txt"
    
    info_message "Parsing SCA policy: $(basename "$policy_file")"
    
    # Check if yq is available
    check_yq_availability
    
    # Validate YAML syntax
    if ! yq eval '.' "$policy_file" >/dev/null 2>&1; then
        error_exit "Invalid YAML syntax in policy file: $policy_file"
    fi
    
    # Extract check definitions using yq
    yq eval '.checks[] | 
        (.id // "unknown") + ":" + 
        (.title // "No title") + ":" + 
        (.description // "No description") + ":" + 
        (.remediation // "No remediation") + ":" + 
        (.condition // "any") + ":" + 
        ((.rules // []) | join("|"))' "$policy_file" > "$temp_file" 2>/dev/null
    
    if [ ! -s "$temp_file" ]; then
        rm -f "$temp_file"
        error_exit "No SCA checks found in policy file or parsing failed"
    fi
    
    local check_count
    check_count=$(wc -l < "$temp_file")
    info_message "Parsed $check_count SCA checks from policy file"
    
    echo "$temp_file"
}

#######################################
# SCA Check Execution Functions
#######################################

# Execute a single SCA check rule
execute_sca_rule() {
    local rule="$1"
    local check_id="$2"
    
    # Parse rule format: c:command or f:file or r:registry, etc.
    local rule_type
    rule_type=$(echo "$rule" | cut -d':' -f1)
    local rule_content
    rule_content=$(echo "$rule" | cut -d':' -f2-)
    
    debug_message "Executing rule type '$rule_type' for check $check_id: $rule_content"
    
    case "$rule_type" in
        "c")
            # Command execution rule
            local command
            command=$(echo "$rule_content" | sed 's/ -> r:.*//')
            local expected_regex
            expected_regex=$(echo "$rule_content" | sed 's/.*-> r://' | sed 's/^//' | sed 's/$//')
            
            if [ "$DRY_RUN" = "true" ]; then
                debug_message "[DRY RUN] Would execute: $command"
                return 0
            fi
            
            local output
            output=$(eval "$command" 2>/dev/null || echo "")
            
            if [ -n "$expected_regex" ]; then
                echo "$output" | grep -qE "$expected_regex"
                return $?
            else
                [ -n "$output" ]
                return $?
            fi
            ;;
        "f")
            # File check rule
            local file_path
            file_path=$(echo "$rule_content" | sed 's/ -> .*//')
            
            if [ "$DRY_RUN" = "true" ]; then
                debug_message "[DRY RUN] Would check file: $file_path"
                return 0
            fi
            
            [ -f "$file_path" ]
            return $?
            ;;
        "not")
            # Negated rule
            local inner_rule
            inner_rule=$(echo "$rule_content" | sed 's/^not //')
            execute_sca_rule "$inner_rule" "$check_id"
            local result=$?
            [ $result -ne 0 ]
            return $?
            ;;
        *)
            warn_message "Unknown rule type: $rule_type in check $check_id"
            return 1
            ;;
    esac
}

# Execute all rules for a check and determine pass/fail
execute_sca_check() {
    local check_id="$1"
    local title="$2"
    local condition="$3"
    local rules="$4"
    
    debug_message "Executing SCA check $check_id: $title"
    debug_message "Condition: $condition"
    
    local passed_count=0
    local total_count=0
    
    # Split rules by | and execute each
    echo "$rules" | tr '|' '\n' | while IFS= read -r rule; do
        if [ -n "$rule" ]; then
            total_count=$((total_count + 1))
            if execute_sca_rule "$rule" "$check_id"; then
                passed_count=$((passed_count + 1))
            fi
        fi
    done
    
    # Evaluate condition (any, all, none)
    case "$condition" in
        "any")
            [ $passed_count -gt 0 ]
            return $?
            ;;
        "all")
            [ $passed_count -eq $total_count ]
            return $?
            ;;
        "none")
            [ $passed_count -eq 0 ]
            return $?
            ;;
        *)
            # Default to any
            [ $passed_count -gt 0 ]
            return $?
            ;;
    esac
}

# Validate/verify that a fix was applied successfully
verify_sca_fix() {
    local check_id="$1"
    local title="$2"
    local condition="$3"
    local rules="$4"
    
    info_message "Verifying fix for check $check_id: $title"
    
    # Wait a moment for system changes to take effect
    sleep 2
    
    if execute_sca_check "$check_id" "$title" "$condition" "$rules"; then
        success_message "✓ Verification passed: Check $check_id now complies"
        return 0
    else
        warn_message "✗ Verification failed: Check $check_id still fails after remediation"
        return 1
    fi
}

# Prompt user for action on failed check
prompt_user_action() {
    local check_id="$1"
    local title="$2"
    local remediation="$3"
    
    if [ "$INTERACTIVE" != "true" ]; then
        return 1  # Skip if not interactive
    fi
    
    echo ""
    error_message "SCA Check Failed:"
    echo "  ID: $check_id"
    echo "  Title: $title"
    echo ""
    if [ -n "$remediation" ]; then
        echo "Recommended remediation:"
        echo "$remediation" | fold -s -w 70 | sed 's/^/  /'
        echo ""
    fi
    
    while true; do
        printf "Action: [A]pply remediation, [I]gnore, [Q]uit? "
        read -r response < /dev/tty
        case "$response" in
            [Aa]*)
                return 0  # Apply
                ;;
            [Ii]*)
                return 1  # Ignore
                ;;
            [Qq]*)
                info_message "User requested quit"
                cleanup_and_exit 0
                ;;
            *)
                echo "Please enter A, I, or Q"
                ;;
        esac
    done
}

#######################################
# SCA Remediation Functions
#######################################

# Apply automated remediation for known checks
apply_sca_remediation() {
    local check_id="$1"
    local title="$2"
    local remediation="$3"
    
    info_message "Applying remediation for check $check_id: $title"
    
    # Common remediations based on check patterns
    case "$check_id" in
        35001)  # macOS Auto Update
            apply_macos_auto_update
            ;;
        35002)  # macOS Download Updates
            apply_macos_download_updates
            ;;
        *)
            # Try to extract and execute remediation commands from text
            apply_generic_remediation "$remediation" "$check_id"
            ;;
    esac
}

# Apply macOS auto update remediation
apply_macos_auto_update() {
    info_message "Enabling macOS automatic update checking..."
    
    if [ "$DRY_RUN" = "true" ]; then
        info_message "[DRY RUN] Would enable AutomaticCheckEnabled"
        return 0
    fi
    
    maybe_sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticCheckEnabled -bool true
    if [ $? -eq 0 ]; then
        success_message "Auto update checking enabled"
        FIXES_APPLIED=$((FIXES_APPLIED + 1))
        return 0
    else
        error_message "Failed to enable auto update checking"
        return 1
    fi
}

# Apply macOS download updates remediation
apply_macos_download_updates() {
    info_message "Enabling macOS automatic update downloads..."
    
    if [ "$DRY_RUN" = "true" ]; then
        info_message "[DRY RUN] Would enable AutomaticDownload"
        return 0
    fi
    
    maybe_sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticDownload -bool true
    if [ $? -eq 0 ]; then
        success_message "Auto update downloads enabled"
        FIXES_APPLIED=$((FIXES_APPLIED + 1))
        return 0
    else
        error_message "Failed to enable auto update downloads"
        return 1
    fi
}

# Apply generic remediation by parsing commands from remediation text
apply_generic_remediation() {
    local remediation="$1"
    local check_id="$2"
    
    # Extract commands from remediation text (look for $ command patterns)
    local commands
    commands=$(echo "$remediation" | grep -o '\$ [^$]*' | sed 's/^\$ //' | head -5)
    
    if [ -n "$commands" ]; then
        info_message "Applying extracted commands for check $check_id"
        echo "$commands" | while IFS= read -r command; do
            if [ -n "$command" ]; then
                debug_message "Executing: $command"
                if [ "$DRY_RUN" = "true" ]; then
                    info_message "[DRY RUN] Would execute: $command"
                else
                    if eval "$command" 2>/dev/null; then
                        debug_message "Command successful: $command"
                    else
                        warn_message "Command failed: $command"
                    fi
                fi
            fi
        done
        FIXES_APPLIED=$((FIXES_APPLIED + 1))
    else
        warn_message "No extractable commands found in remediation for check $check_id"
        info_message "Manual remediation required:"
        echo "$remediation" | fold -s -w 70 | sed 's/^/  /'
    fi
}

#######################################
# Main SCA Processing Functions
#######################################

# Run SCA scan using selected policy
run_sca_scan() {
    local policy_file="$1"
    
    if [ ! -f "$policy_file" ]; then
        error_exit "SCA policy file not found: $policy_file"
    fi
    
    info_message "Running SCA scan with policy: $(basename "$policy_file")"
    
    # Parse the policy file
    local checks_file
    checks_file=$(parse_sca_policy "$policy_file")
    
    if [ ! -f "$checks_file" ] || [ ! -s "$checks_file" ]; then
        error_exit "Failed to parse SCA policy or no checks found"
    fi
    
    local total_checks=0
    local failed_checks=0
    
    # Process each check
    while IFS=':' read -r check_id title description remediation condition rules; do
        if [ -n "$check_id" ]; then
            total_checks=$((total_checks + 1))
            
            if execute_sca_check "$check_id" "$title" "$condition" "$rules"; then
                success_message "✓ Check $check_id passed: $title"
                TESTS_PASSED=$((TESTS_PASSED + 1))
            else
                error_message "✗ Check $check_id failed: $title"
                TESTS_FAILED=$((TESTS_FAILED + 1))
                failed_checks=$((failed_checks + 1))
                
                # Log failure details
                if [ -d "$(dirname "$LOG_FILE")" ] && [ -w "$(dirname "$LOG_FILE")" ]; then
                    echo "FAILED_CHECK:$check_id:$title:$description:$remediation" >> "$LOG_FILE"
                fi
                
                # Handle remediation
                if [ "$SCAN_ONLY" != "true" ]; then
                    if prompt_user_action "$check_id" "$title" "$remediation"; then
                        apply_sca_remediation "$check_id" "$title" "$remediation"
                        
                        # Verify the fix was applied successfully
                        if verify_sca_fix "$check_id" "$title" "$condition" "$rules"; then
                            TESTS_FAILED=$((TESTS_FAILED - 1))
                            TESTS_PASSED=$((TESTS_PASSED + 1))
                        fi
                    else
                        info_message "Skipping remediation for check $check_id"
                    fi
                fi
            fi
        fi
    done < "$checks_file"
    
    # Cleanup temporary file
    rm -f "$checks_file"
    
    info_message "SCA scan completed: $total_checks total checks, $failed_checks failed"
    
    return 0
}

#######################################
# Main execution functions
#######################################

show_help() {
    cat << EOF
$SCRIPT_NAME v$SCRIPT_VERSION

DESCRIPTION:
    Automated Wazuh SCA scanning with real CIS benchmark policies

USAGE:
    $SCRIPT_NAME [OPTIONS]

OPTIONS:
    -s, --scan-only         Run scan only (no fixes)
    -l, --log-level LEVEL   Set log level (DEBUG, INFO, WARNING, ERROR)
    -d, --dry-run           Show what would be done without executing
    -n, --non-interactive   Run without user prompts
    -h, --help              Show this help message

EXAMPLES:
    $SCRIPT_NAME                           # Full scan with interactive remediation
    $SCRIPT_NAME --scan-only               # Only run SCA scan
    $SCRIPT_NAME --dry-run                 # Preview all actions
    $SCRIPT_NAME --non-interactive         # Run without prompts

REQUIREMENTS:
    - yq (YAML processor) must be installed for parsing policy files
    - Root privileges (script will use sudo if available)
    - Wazuh agent properly installed and configured

EOF
}

parse_arguments() {
    while [ $# -gt 0 ]; do
        case $1 in
            -s|--scan-only)
                SCAN_ONLY=true
                shift
                ;;
            -l|--log-level)
                LOG_LEVEL="$2"
                shift 2
                ;;
            -d|--dry-run)
                DRY_RUN=true
                shift
                ;;
            -n|--non-interactive)
                INTERACTIVE=false
                shift
                ;;
            -h|--help)
                show_help
                exit 0
                ;;
            *)
                error_message "Unknown option: $1"
                show_help
                exit 1
                ;;
        esac
    done
    
    # Validate arguments
    case "$LOG_LEVEL" in
        DEBUG|INFO|WARNING|ERROR) ;;
        *) error_exit "Invalid log level: $LOG_LEVEL" ;;
    esac
}

main() {
    parse_arguments "$@"
    
    # Initialize
    check_wazuh_installed
    create_directories
    
    info_message "Starting Wazuh SCA automation (v$SCRIPT_VERSION)"
    info_message "OS: $OS_TYPE, Log Level: $LOG_LEVEL, Dry Run: $DRY_RUN, Interactive: $INTERACTIVE"
    
    # Detect SCA policy once in main
    local selected_policy
    selected_policy=$(detect_sca_policy)
    
    info_message "Using SCA policy: $(basename "$selected_policy")"
    
    # Run the SCA scan and remediation
    run_sca_scan "$selected_policy"
    
    # Final summary
    if [ $TESTS_FAILED -gt 0 ]; then
        warn_message "Some SCA checks failed. Review the log for details."
        if [ "$INTERACTIVE" = "true" ]; then
            info_message "Failed checks logged to: $LOG_FILE"
        fi
        exit 1
    fi
    
    success_message "All SCA checks completed successfully!"
}

# Execute main function with all arguments
main "$@"