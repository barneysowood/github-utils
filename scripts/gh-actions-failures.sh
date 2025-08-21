#!/usr/bin/env bash

# gh-actions-failures.sh - Summarise GitHub Actions failures
# 
# Usage: gh-actions-failures.sh REPO WORKFLOW [DAYS]
#
# Arguments:
#   REPO         Repository in format 'owner/repo'
#   WORKFLOW     Workflow name or file (e.g., 'ci.yml' or 'CI')
#   DAYS         Number of days to look back (default: 7)

set -eo pipefail

# Function to display usage information
usage() {
    cat << EOF
Usage: $(basename "$0") REPO WORKFLOW [DAYS]

Summarise GitHub Actions failures for a specific workflow.

Arguments:
  REPO         Repository in format 'owner/repo'
  WORKFLOW     Workflow name or file (e.g., 'ci.yml' or 'CI')
  DAYS         Number of days to look back (default: 3)

Options:
  -h           Display this help message and exit

Examples:
  $(basename "$0") microsoft/vscode .github/workflows/ci.yml
  $(basename "$0") microsoft/vscode "CI" 7
EOF
    exit 1
}

# Function to check if gh command is installed
check_gh() {
    if ! command -v gh &> /dev/null; then
        echo "Error: GitHub CLI (gh) is not installed or not in PATH"
        echo "Please install it from: https://cli.github.com/"
        exit 1
    fi

    # Check if user is authenticated with gh
    if ! gh auth status &> /dev/null; then
        echo "Error: You are not authenticated with GitHub CLI"
        echo "Please run 'gh auth login' first"
        exit 1
    fi
}

# Function to get date N days ago in ISO format
get_date_days_ago() {
    local days="$1"
    if command -v gdate &> /dev/null; then
        # macOS with GNU coreutils
        gdate -d "${days} days ago" --iso-8601=seconds
    else
        # Linux
        date -d "${days} days ago" --iso-8601=seconds
    fi
}


# Function to analyze workflow failures
analyze_failures() {
    local repo="$1"
    local workflow_query="$2"
    local days="$3"
    local since_date
    
    since_date=$(get_date_days_ago "$days")
    
    # Find the workflow - try both ID and filename approaches
    echo "Looking up workflow '$workflow_query'..."
    local workflow_identifier workflow_name
    
    # First get workflow info to use both ID and filename
    local workflows
    if ! workflows=$(gh api "repos/$repo/actions/workflows" --paginate); then
        echo "Error: Failed to fetch workflows from repository $repo"
        exit 1
    fi
    
    # Try to find workflow by exact name match first
    local workflow_info
    workflow_info=$(echo "$workflows" | jq -r --arg query "$workflow_query" \
        '.workflows[] | select(.name == $query)')
    
    # If not found by name, try by filename
    if [[ -z "$workflow_info" || "$workflow_info" == "null" ]]; then
        workflow_info=$(echo "$workflows" | jq -r --arg query "$workflow_query" \
            '.workflows[] | select(.path | endswith($query))')
    fi
    
    # If still not found, try case-insensitive name match
    if [[ -z "$workflow_info" || "$workflow_info" == "null" ]]; then
        workflow_info=$(echo "$workflows" | jq -r --arg query "${workflow_query,,}" \
            '.workflows[] | select(.name | ascii_downcase == $query)')
    fi
    
    if [[ -z "$workflow_info" || "$workflow_info" == "null" ]]; then
        echo "Error: Workflow '$workflow_query' not found in repository $repo"
        echo
        echo "Available workflows:"
        echo "$workflows" | jq -r '.workflows[] | "  \(.name) (\(.path))"'
        exit 1
    fi
    
    workflow_identifier=$(echo "$workflow_info" | jq -r '.path | split("/") | last')
    workflow_name=$(echo "$workflow_info" | jq -r '.name')
    
    echo "Analyzing GitHub Actions failures for:"
    echo "  Repository: $repo"
    echo "  Workflow: $workflow_name"
    echo "  Period: Last $days days (since $since_date)"
    echo "=================================================="
    echo
    
    # Fetch workflow runs using gh run list command
    echo "Fetching workflow runs..."
    local runs_json
    if ! runs_json=$(gh run list --repo "$repo" --workflow "$workflow_name" \
        --json status,conclusion,createdAt,number,headSha,headBranch,url \
        --limit 100 2>&1); then
        echo "Error: Failed to fetch workflow runs"
        echo "Response: $runs_json"
        exit 1
    fi
    
    # Filter runs by date and status
    local filtered_runs
    filtered_runs=$(echo "$runs_json" | jq --arg since "$since_date" \
        '[.[] | select(.createdAt >= $since and .status == "completed")]')
    
    # Check if any runs were found
    local total_runs
    total_runs=$(echo "$filtered_runs" | jq 'length')
    if [[ "$total_runs" -eq 0 ]]; then
        echo "No workflow runs found for the specified period."
        exit 0
    fi
    
    echo "Found $total_runs workflow runs"
    echo
    
    # Filter failed runs and process each
    local failed_runs
    failed_runs=$(echo "$filtered_runs" | jq -r '.[] | select(.conclusion == "failure")')
    
    if [[ -z "$failed_runs" || "$failed_runs" == "null" ]]; then
        echo "No failed workflow runs found in the specified period."
        local success_rate
        success_rate="100.0"
        echo "Analysis complete."
        echo "Total runs: $total_runs"
        echo "Failed runs: 0"
        echo "Success rate: $success_rate%"
        exit 0
    fi
    
    local failed_count
    failed_count=$(echo "$filtered_runs" | jq '[.[] | select(.conclusion == "failure")] | length')
    echo "Found $failed_count failed workflow runs"
    echo
    
    # Process each failed run
    echo "$failed_runs" | jq -c '.' | while IFS= read -r run_data; do
        local run_number run_created_at run_head_sha run_head_branch run_url
        run_number=$(echo "$run_data" | jq -r '.number')
        run_created_at=$(echo "$run_data" | jq -r '.createdAt')
        run_head_sha=$(echo "$run_data" | jq -r '.headSha')
        run_head_branch=$(echo "$run_data" | jq -r '.headBranch')
        run_url=$(echo "$run_data" | jq -r '.url')
        
        echo "----------------------------------------"
        echo "Workflow Run #$run_number"
        echo "Date: $run_created_at"
        echo "Branch: $run_head_branch"
        echo "Commit: ${run_head_sha:0:7}"
        echo "Run URL: $run_url"
        echo
        
        # Extract run ID from URL to get jobs
        local run_id
        run_id=$(echo "$run_url" | sed 's/.*\/runs\///')
        
        # Get failed jobs for this run (with pagination to get all jobs)
        local jobs_json
        if jobs_json=$(gh api "repos/$repo/actions/runs/$run_id/jobs" --paginate 2>/dev/null); then
            local failed_jobs
            failed_jobs=$(echo "$jobs_json" | jq -r '.jobs[] | select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "timed_out") | "\(.name) - \(.conclusion)"')
            
            if [[ -n "$failed_jobs" ]]; then
                echo "Failed Jobs:"
                echo "$failed_jobs" | sed 's/^/  /'
            else
                echo "No failed jobs found (run may have failed for other reasons)"
            fi
        else
            echo "Could not fetch job details for this run"
        fi
        echo
        
        # Add a small delay to avoid rate limiting
        sleep 0.1
    done
    
    echo "Analysis complete."
    echo "Total runs: $total_runs"
    echo "Failed runs: $failed_count"
    local success_rate
    if [[ "$total_runs" -gt 0 ]]; then
        success_rate=$(echo "scale=1; 100 * ($total_runs - $failed_count) / $total_runs" | bc -l 2>/dev/null || echo "N/A")
    else
        success_rate="N/A"
    fi
    echo "Success rate: $success_rate%"
}

# Parse command-line options
while getopts "h" opt; do
    case $opt in
        h)
            usage
            ;;
        \?)
            echo "Invalid option: -$OPTARG" >&2
            usage
            ;;
    esac
done

# Shift past the options
shift $((OPTIND - 1))

# Check for the required positional arguments
if [[ $# -lt 2 ]]; then
    echo "Error: Repository and workflow are required arguments"
    usage
fi

repo="$1"
workflow="$2"
days="${3:-3}"

# Validate arguments
if ! [[ "$repo" =~ ^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$ ]]; then
    echo "Error: Repository must be in the format 'owner/repo'"
    exit 1
fi

if ! [[ "$days" =~ ^[0-9]+$ ]] || [[ "$days" -le 0 ]]; then
    echo "Error: Days must be a positive integer"
    exit 1
fi

# Check if gh command is installed and authenticated
check_gh

# Run the analysis
analyze_failures "$repo" "$workflow" "$days"