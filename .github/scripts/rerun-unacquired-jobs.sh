#!/usr/bin/env bash
# Reruns the jobs of a finished CI run when every unsuccessful job was cancelled
# because GitHub never assigned it a runner. Any other failure, including a
# failed test or a run cancelled by a newer push, is left for a person.
#
# Environment:
#   GH_REPO       owner/repo
#   RUN_ID        CI run to check
#   DRY_RUN       "true" to report the decision without rerunning
#   MAX_ATTEMPTS  highest run attempt to allow, counting the first run (default 3)
#   ATTEMPT       attempt to inspect (default: the run's latest attempt)
set -euo pipefail

max_attempts="${MAX_ATTEMPTS:-3}"
summary_file="${GITHUB_STEP_SUMMARY:-/dev/null}"

report() {
    echo "$1"
    echo "$1" >> "$summary_file"
}

if [[ ! "$RUN_ID" =~ ^[0-9]+$ ]]; then
    echo "::error::RUN_ID must be a number, got '$RUN_ID'."
    exit 1
fi

run=$(gh api "repos/$GH_REPO/actions/runs/$RUN_ID")
attempt="${ATTEMPT:-$(jq -r '.run_attempt' <<< "$run")}"
branch=$(jq -r '.head_branch' <<< "$run")
workflow_id=$(jq -r '.workflow_id' <<< "$run")
run_url=$(jq -r '.html_url' <<< "$run")

# Rerunning an older run would cancel the newer one in the same concurrency group.
encoded_branch=$(jq -rn --arg b "$branch" '$b | @uri')
latest=$(gh api "repos/$GH_REPO/actions/workflows/$workflow_id/runs?branch=$encoded_branch&per_page=1" --jq '.workflow_runs[0].id')
if [[ "$latest" != "$RUN_ID" ]]; then
    report "Not rerunning: run $latest is newer than run $RUN_ID on \`$branch\`."
    exit 0
fi

jobs=$(gh api --paginate "repos/$GH_REPO/actions/runs/$RUN_ID/attempts/$attempt/jobs" \
    --jq '.jobs[] | select(.conclusion != "success" and .conclusion != "skipped") | [.id, .conclusion, .name] | @tsv')
if [[ -z "$jobs" ]]; then
    report "Nothing to rerun: attempt $attempt of run $RUN_ID has no unsuccessful jobs."
    exit 0
fi

unacquired=()
while IFS=$'\t' read -r job_id conclusion name; do
    annotations=""
    if [[ "$conclusion" == "cancelled" ]]; then
        annotations=$(gh api "repos/$GH_REPO/check-runs/$job_id/annotations" --jq '.[].message')
    fi
    if [[ "$annotations" != *"not acquired by Runner"* ]]; then
        report "Not rerunning: \`$name\` ended as $conclusion, not as a job that never got a runner."
        exit 0
    fi
    unacquired+=("$name")
done <<< "$jobs"

names=$(printf '%s, ' "${unacquired[@]}")
names="${names%, }"

if (( attempt >= max_attempts )); then
    echo "::warning title=Jobs never got a runner::$names in run $RUN_ID, after $attempt attempts. Not rerunning again."
    report "Not rerunning: $names never got a runner in $run_url, and the run has used all $max_attempts attempts."
    exit 0
fi

if [[ "$DRY_RUN" == "true" ]]; then
    report "Dry run: would rerun $names in $run_url (attempt $attempt of $max_attempts)."
    exit 0
fi

gh run rerun "$RUN_ID" --failed
echo "::notice title=Reran jobs that never got a runner::$names in run $RUN_ID, attempt $((attempt + 1)) of $max_attempts."
report "Reran $names in $run_url, which never got a runner. This is attempt $((attempt + 1)) of $max_attempts."
