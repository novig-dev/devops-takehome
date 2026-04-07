#!/usr/bin/env bash
#
# ECS Battle Test Script
# Tests all permutations of service startup/shutdown order with random delays ("stutters")
# to verify services can handle any ordering without panics.
#
# Usage:
#   ./ecs-battle-test.sh --cluster <cluster-name> --services "svc1,svc2,svc3,svc4"
#   ./ecs-battle-test.sh --cluster cftc-prod --services "kafka,db,api,worker" --dry-run
#
# Options:
#   --cluster       ECS cluster name (required)
#   --services      Comma-separated list of 4 service names (required)
#   --min-stutter   Minimum delay between operations in seconds (default: 1)
#   --max-stutter   Maximum delay between operations in seconds (default: 10)
#   --dry-run       Print commands without executing
#   --skip-shutdown Skip shutdown phase (only test startup orders)
#   --verbose       Show detailed output
#

set -euo pipefail

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Default configuration
CLUSTER=""
SERVICES=()
MIN_STUTTER=1
MAX_STUTTER=10
DRY_RUN=false
SKIP_SHUTDOWN=false
VERBOSE=false
PERMUTATION_COUNT=0
FAILURE_COUNT=0

log() {
    echo -e "${BLUE}[$(date '+%Y-%m-%d %H:%M:%S')]${NC} $*"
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

usage() {
    head -25 "$0" | tail -20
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
        --min-stutter)
            MIN_STUTTER="$2"
            shift 2
            ;;
        --max-stutter)
            MAX_STUTTER="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --skip-shutdown)
            SKIP_SHUTDOWN=true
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

if [[ ${#SERVICES[@]} -ne 4 ]]; then
    log_error "Exactly 4 services required for 4! permutation testing (got ${#SERVICES[@]})"
    usage
fi

# Generate random stutter delay
stutter() {
    local delay
    delay=$(awk -v min="$MIN_STUTTER" -v max="$MAX_STUTTER" 'BEGIN{srand(); print int(min+rand()*(max-min+1))}')
    if [[ "$VERBOSE" == true ]]; then
        log "  Stuttering for ${delay}s..."
    fi
    if [[ "$DRY_RUN" == false ]]; then
        sleep "$delay"
    fi
}

# Set service desired count
set_service_count() {
    local service="$1"
    local count="$2"

    if [[ "$VERBOSE" == true ]]; then
        log "  Setting $service desired count to $count"
    fi

    local cmd="aws ecs update-service --cluster $CLUSTER --service $service --desired-count $count"

    if [[ "$DRY_RUN" == true ]]; then
        echo "    [DRY-RUN] $cmd"
    else
        if ! $cmd --query 'service.serviceName' --output text 2>&1; then
            return 1
        fi
    fi
}

# Wait for service to stabilize
wait_for_service() {
    local service="$1"
    local timeout="${2:-300}"

    if [[ "$VERBOSE" == true ]]; then
        log "  Waiting for $service to stabilize (timeout: ${timeout}s)..."
    fi

    local cmd="aws ecs wait services-stable --cluster $CLUSTER --services $service"

    if [[ "$DRY_RUN" == true ]]; then
        echo "    [DRY-RUN] $cmd"
        return 0
    fi

    if timeout "$timeout" $cmd 2>&1; then
        return 0
    else
        return 1
    fi
}

# Check for panics/errors in service logs
check_for_panics() {
    local service="$1"
    local since="${2:-5m}"

    if [[ "$DRY_RUN" == true ]]; then
        echo "    [DRY-RUN] Checking logs for $service"
        return 0
    fi

    # Get task ARN for the service
    local task_arn
    task_arn=$(aws ecs list-tasks --cluster "$CLUSTER" --service-name "$service" --query 'taskArns[0]' --output text 2>/dev/null || echo "")

    if [[ -z "$task_arn" || "$task_arn" == "None" ]]; then
        if [[ "$VERBOSE" == true ]]; then
            log_warn "  No running tasks found for $service"
        fi
        return 0
    fi

    # Get log group from task definition
    local task_def
    task_def=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$task_arn" --query 'tasks[0].taskDefinitionArn' --output text 2>/dev/null || echo "")

    if [[ -z "$task_def" ]]; then
        return 0
    fi

    local log_group
    log_group=$(aws ecs describe-task-definition --task-definition "$task_def" \
        --query 'taskDefinition.containerDefinitions[0].logConfiguration.options."awslogs-group"' \
        --output text 2>/dev/null || echo "")

    if [[ -z "$log_group" || "$log_group" == "None" ]]; then
        return 0
    fi

    # Check for panic patterns
    local panic_count
    panic_count=$(aws logs filter-log-events \
        --log-group-name "$log_group" \
        --start-time "$(($(date +%s) - 300))000" \
        --filter-pattern "?panic ?PANIC ?fatal ?FATAL ?\"thread.*panicked\"" \
        --query 'length(events)' \
        --output text 2>/dev/null || echo "0")

    if [[ "$panic_count" -gt 0 ]]; then
        log_error "  Found $panic_count panic/fatal messages in $service logs!"
        return 1
    fi

    return 0
}

# Generate all permutations of an array (heap's algorithm)
# Results stored in PERMUTATIONS array
declare -a PERMUTATIONS
generate_permutations() {
    local -a arr=("$@")
    local n=${#arr[@]}
    local -a c

    for ((i = 0; i < n; i++)); do
        c[i]=0
    done

    # Add first permutation
    PERMUTATIONS+=("${arr[*]}")

    local i=0
    while ((i < n)); do
        if ((c[i] < i)); then
            if ((i % 2 == 0)); then
                # Swap arr[0] and arr[i]
                local tmp="${arr[0]}"
                arr[0]="${arr[i]}"
                arr[i]="$tmp"
            else
                # Swap arr[c[i]] and arr[i]
                local tmp="${arr[c[i]]}"
                arr[c[i]]="${arr[i]}"
                arr[i]="$tmp"
            fi
            PERMUTATIONS+=("${arr[*]}")
            ((c[i]++))
            i=0
        else
            c[i]=0
            ((i++))
        fi
    done
}

# Run a single permutation test
run_permutation() {
    local perm_num="$1"
    shift
    local -a order=("$@")

    echo ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "Permutation $perm_num/24: ${order[*]}"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    local has_failure=false

    # Phase 1: Shutdown all services (if not skipped)
    if [[ "$SKIP_SHUTDOWN" == false ]]; then
        log "Phase 1: Shutting down all services..."
        for svc in "${order[@]}"; do
            if ! set_service_count "$svc" 0; then
                log_error "Failed to shutdown $svc"
                has_failure=true
            fi
            stutter
        done

        # Wait for all to be down
        log "Waiting for services to stop..."
        for svc in "${order[@]}"; do
            if ! wait_for_service "$svc" 120; then
                log_warn "Timeout waiting for $svc to stop"
            fi
        done
        stutter
    fi

    # Phase 2: Start services in permutation order
    log "Phase 2: Starting services in order: ${order[*]}"
    for svc in "${order[@]}"; do
        if ! set_service_count "$svc" 1; then
            log_error "Failed to start $svc"
            has_failure=true
        fi
        stutter
    done

    # Phase 3: Wait for stabilization and check for panics
    log "Phase 3: Waiting for stabilization and checking for panics..."
    for svc in "${order[@]}"; do
        if ! wait_for_service "$svc" 300; then
            log_error "Service $svc failed to stabilize!"
            has_failure=true
        fi

        if ! check_for_panics "$svc"; then
            log_error "Panic detected in $svc!"
            has_failure=true
        fi
    done

    if [[ "$has_failure" == true ]]; then
        log_error "Permutation $perm_num FAILED: ${order[*]}"
        ((FAILURE_COUNT++))
        return 1
    else
        log_success "Permutation $perm_num PASSED: ${order[*]}"
        return 0
    fi
}

# Main execution
main() {
    echo ""
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║              ECS Battle Test - 4! Permutations               ║"
    echo "╠══════════════════════════════════════════════════════════════╣"
    echo "║  Cluster:    $CLUSTER"
    echo "║  Services:   ${SERVICES[*]}"
    echo "║  Stutter:    ${MIN_STUTTER}s - ${MAX_STUTTER}s"
    echo "║  Dry Run:    $DRY_RUN"
    echo "╚══════════════════════════════════════════════════════════════╝"
    echo ""

    if [[ "$DRY_RUN" == true ]]; then
        log_warn "DRY RUN MODE - No actual changes will be made"
    fi

    # Generate all 24 permutations
    log "Generating all 24 permutations of services..."
    generate_permutations "${SERVICES[@]}"

    log "Starting battle test with ${#PERMUTATIONS[@]} permutations..."

    local start_time
    start_time=$(date +%s)

    # Run each permutation
    for i in "${!PERMUTATIONS[@]}"; do
        ((PERMUTATION_COUNT++))
        read -ra perm_array <<< "${PERMUTATIONS[$i]}"
        run_permutation "$PERMUTATION_COUNT" "${perm_array[@]}" || true
    done

    local end_time
    end_time=$(date +%s)
    local duration=$((end_time - start_time))

    # Final report
    echo ""
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║                    Battle Test Complete                      ║"
    echo "╠══════════════════════════════════════════════════════════════╣"
    echo "║  Total Permutations:  $PERMUTATION_COUNT"
    echo "║  Passed:              $((PERMUTATION_COUNT - FAILURE_COUNT))"
    echo "║  Failed:              $FAILURE_COUNT"
    echo "║  Duration:            ${duration}s"
    echo "╚══════════════════════════════════════════════════════════════╝"

    if [[ "$FAILURE_COUNT" -gt 0 ]]; then
        log_error "Battle test completed with $FAILURE_COUNT failures!"
        exit 1
    else
        log_success "All permutations passed! Services are battle-tested."
        exit 0
    fi
}

main
