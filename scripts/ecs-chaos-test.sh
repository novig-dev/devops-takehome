#!/usr/bin/env bash
#
# ECS Chaos Test Script
# Randomly starts/stops services in chaotic patterns to verify resilience.
# Complements ecs-battle-test.sh which tests ordered permutations.
#
# Usage:
#   ./ecs-chaos-test.sh --cluster <cluster-name> --services "svc1,svc2,svc3,svc4"
#   ./ecs-chaos-test.sh --cluster cftc-prod --services "kafka,db,api,worker" --duration 30m
#
# Options:
#   --cluster       ECS cluster name (required)
#   --services      Comma-separated list of service names (required)
#   --duration      How long to run chaos (e.g., 10m, 1h) (default: 10m)
#   --min-interval  Minimum seconds between actions (default: 5)
#   --max-interval  Maximum seconds between actions (default: 30)
#   --dry-run       Print commands without executing
#   --verbose       Show detailed output
#

set -euo pipefail

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

# Default configuration
CLUSTER=""
SERVICES=()
DURATION_SECONDS=600  # 10 minutes
MIN_INTERVAL=5
MAX_INTERVAL=30
DRY_RUN=false
VERBOSE=false

# Tracking
ACTION_COUNT=0
PANIC_COUNT=0
START_TIME=0

log() {
    echo -e "${BLUE}[$(date '+%Y-%m-%d %H:%M:%S')]${NC} $*"
}

log_action() {
    echo -e "${CYAN}[$(date '+%Y-%m-%d %H:%M:%S')] →${NC} $*"
}

log_success() {
    echo -e "${GREEN}[$(date '+%Y-%m-%d %H:%M:%S')] ✓${NC} $*"
}

log_error() {
    echo -e "${RED}[$(date '+%Y-%m-%d %H:%M:%S')] ✗${NC} $*"
}

log_warn() {
    echo -e "${YELLOW}[$(date '+%Y-%m-%d %H:%M:%S')] !${NC} $*"
}

# Parse duration string (e.g., "10m", "1h", "30s")
parse_duration() {
    local duration="$1"
    local value="${duration%[smh]}"
    local unit="${duration: -1}"

    case "$unit" in
        s) echo "$value" ;;
        m) echo "$((value * 60))" ;;
        h) echo "$((value * 3600))" ;;
        *) echo "$duration" ;;  # Assume seconds if no unit
    esac
}

usage() {
    head -20 "$0" | tail -15
    exit 1
}

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --cluster)
            CLUSTER="$2"
            shift 2
            ;;
        --services)
            IFS=',' read -ra SERVICES <<< "$2"
            shift 2
            ;;
        --duration)
            DURATION_SECONDS=$(parse_duration "$2")
            shift 2
            ;;
        --min-interval)
            MIN_INTERVAL="$2"
            shift 2
            ;;
        --max-interval)
            MAX_INTERVAL="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --verbose)
            VERBOSE=true
            shift
            ;;
        -h|--help)
            usage
            ;;
        *)
            echo "Unknown option: $1"
            usage
            ;;
    esac
done

# Validate inputs
if [[ -z "$CLUSTER" ]]; then
    log_error "Cluster name is required"
    usage
fi

if [[ ${#SERVICES[@]} -eq 0 ]]; then
    log_error "At least one service required"
    usage
fi

# Random number in range
random_range() {
    local min="$1"
    local max="$2"
    echo $((min + RANDOM % (max - min + 1)))
}

# Pick random element from array
random_element() {
    local arr=("$@")
    local idx=$((RANDOM % ${#arr[@]}))
    echo "${arr[$idx]}"
}

# Random delay between actions
random_wait() {
    local delay
    delay=$(random_range "$MIN_INTERVAL" "$MAX_INTERVAL")
    if [[ "$VERBOSE" == true ]]; then
        log "Waiting ${delay}s until next action..."
    fi
    if [[ "$DRY_RUN" == false ]]; then
        sleep "$delay"
    fi
}

# Set service desired count
set_service_count() {
    local service="$1"
    local count="$2"

    local cmd="aws ecs update-service --cluster $CLUSTER --service $service --desired-count $count"

    if [[ "$DRY_RUN" == true ]]; then
        echo "  [DRY-RUN] $cmd"
        return 0
    fi

    if $cmd --query 'service.serviceName' --output text >/dev/null 2>&1; then
        return 0
    else
        return 1
    fi
}

# Get current service state
get_service_state() {
    local service="$1"

    if [[ "$DRY_RUN" == true ]]; then
        echo $((RANDOM % 2))  # Random state for dry run
        return 0
    fi

    local count
    count=$(aws ecs describe-services --cluster "$CLUSTER" --services "$service" \
        --query 'services[0].desiredCount' --output text 2>/dev/null || echo "0")

    echo "$count"
}

# Check for panics
check_all_panics() {
    if [[ "$DRY_RUN" == true ]]; then
        return 0
    fi

    for svc in "${SERVICES[@]}"; do
        local task_arn
        task_arn=$(aws ecs list-tasks --cluster "$CLUSTER" --service-name "$svc" \
            --query 'taskArns[0]' --output text 2>/dev/null || echo "")

        if [[ -z "$task_arn" || "$task_arn" == "None" ]]; then
            continue
        fi

        local task_def
        task_def=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$task_arn" \
            --query 'tasks[0].taskDefinitionArn' --output text 2>/dev/null || echo "")

        if [[ -z "$task_def" ]]; then
            continue
        fi

        local log_group
        log_group=$(aws ecs describe-task-definition --task-definition "$task_def" \
            --query 'taskDefinition.containerDefinitions[0].logConfiguration.options."awslogs-group"' \
            --output text 2>/dev/null || echo "")

        if [[ -z "$log_group" || "$log_group" == "None" ]]; then
            continue
        fi

        local panic_count
        panic_count=$(aws logs filter-log-events \
            --log-group-name "$log_group" \
            --start-time "$((START_TIME * 1000))" \
            --filter-pattern "?panic ?PANIC ?fatal ?FATAL ?\"thread.*panicked\"" \
            --query 'length(events)' \
            --output text 2>/dev/null || echo "0")

        if [[ "$panic_count" -gt 0 ]]; then
            log_error "PANIC DETECTED in $svc!"
            ((PANIC_COUNT += panic_count))
        fi
    done
}

# Random chaos action
perform_chaos_action() {
    local service
    service=$(random_element "${SERVICES[@]}")

    local current_state
    current_state=$(get_service_state "$service")

    local new_state
    local action

    if [[ "$current_state" -eq 0 ]]; then
        new_state=1
        action="START"
    else
        # 70% chance to stop, 30% to restart
        if [[ $(random_range 1 10) -le 7 ]]; then
            new_state=0
            action="STOP"
        else
            new_state=1
            action="RESTART"
        fi
    fi

    ((ACTION_COUNT++))
    log_action "[$ACTION_COUNT] $action $service (${current_state} → ${new_state})"

    if ! set_service_count "$service" "$new_state"; then
        log_error "Failed to $action $service"
        return 1
    fi

    return 0
}

# Print status summary
print_status() {
    local elapsed=$(($(date +%s) - START_TIME))
    local remaining=$((DURATION_SECONDS - elapsed))

    echo ""
    echo "┌─────────────────────────────────────────┐"
    printf "│ %-39s │\n" "Elapsed: ${elapsed}s / ${DURATION_SECONDS}s"
    printf "│ %-39s │\n" "Actions: $ACTION_COUNT"
    printf "│ %-39s │\n" "Panics:  $PANIC_COUNT"
    echo "└─────────────────────────────────────────┘"
    echo ""
}

# Cleanup handler
cleanup() {
    echo ""
    log_warn "Interrupted! Restoring services to running state..."

    for svc in "${SERVICES[@]}"; do
        log "Restarting $svc..."
        set_service_count "$svc" 1 || true
    done

    check_all_panics
    print_status
    exit 130
}

trap cleanup SIGINT SIGTERM

# Main execution
main() {
    echo ""
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║              ECS Chaos Test - Sporadic Mode                  ║"
    echo "╠══════════════════════════════════════════════════════════════╣"
    echo "║  Cluster:    $CLUSTER"
    echo "║  Services:   ${SERVICES[*]}"
    echo "║  Duration:   ${DURATION_SECONDS}s"
    echo "║  Interval:   ${MIN_INTERVAL}s - ${MAX_INTERVAL}s"
    echo "║  Dry Run:    $DRY_RUN"
    echo "╚══════════════════════════════════════════════════════════════╝"
    echo ""

    if [[ "$DRY_RUN" == true ]]; then
        log_warn "DRY RUN MODE - No actual changes will be made"
    fi

    log "Press Ctrl+C to stop and restore services"
    echo ""

    START_TIME=$(date +%s)
    local end_time=$((START_TIME + DURATION_SECONDS))

    # Main chaos loop
    while [[ $(date +%s) -lt $end_time ]]; do
        perform_chaos_action || true

        # Periodic panic check (every 10 actions)
        if [[ $((ACTION_COUNT % 10)) -eq 0 ]]; then
            check_all_panics
        fi

        # Periodic status (every 20 actions)
        if [[ $((ACTION_COUNT % 20)) -eq 0 ]]; then
            print_status
        fi

        random_wait
    done

    # Final checks
    log "Chaos test complete. Running final checks..."
    echo ""

    # Restore all services
    log "Restoring all services to running state..."
    for svc in "${SERVICES[@]}"; do
        set_service_count "$svc" 1 || true
    done

    # Wait a bit for services to stabilize
    if [[ "$DRY_RUN" == false ]]; then
        sleep 30
    fi

    # Final panic check
    check_all_panics

    # Final report
    echo ""
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║                    Chaos Test Complete                       ║"
    echo "╠══════════════════════════════════════════════════════════════╣"
    echo "║  Total Actions:   $ACTION_COUNT"
    echo "║  Panics Found:    $PANIC_COUNT"
    echo "║  Duration:        ${DURATION_SECONDS}s"
    echo "╚══════════════════════════════════════════════════════════════╝"

    if [[ "$PANIC_COUNT" -gt 0 ]]; then
        log_error "Chaos test completed with $PANIC_COUNT panics detected!"
        exit 1
    else
        log_success "No panics detected! Services are resilient to chaos."
        exit 0
    fi
}

main
