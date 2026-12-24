#!/usr/bin/env bash
# Select a validated production package; prefer original training runs.
# Renewal copies preserve the original manifest and must still match the
# successful training run's identity. Never accept a package from another branch.
set -euo pipefail
: "${GITHUB_REPOSITORY:?}" "${TARGET_BRANCH:?}" "${RUNNER_TEMP:?}" "${GITHUB_OUTPUT:?}"

validate_candidate() {
    local root="$1" run_id="$2" source_commit="$3"
    python -m scripts.validate_production_artifacts \
        --artifacts-root "$root" \
        --expected-run-id "$run_id" \
        --expected-source-commit "$source_commit" \
        --expected-source-branch "$TARGET_BRANCH" \
        --verbose
}

select_from_workflow() {
    local workflow="$1" candidates candidate_id candidate_sha root original_id source_commit origin
    if ! candidates=$(gh run list --repo "$GITHUB_REPOSITORY" \
        --workflow "$workflow" --branch "$TARGET_BRANCH" --status success \
        --limit 50 --json databaseId,headSha --jq '.[] | [.databaseId, .headSha] | @tsv'); then
        echo "Could not list $workflow; checking other eligible sources." >&2
        return 1
    fi
    while IFS=$'\t' read -r candidate_id candidate_sha; do
        [[ "$candidate_id" =~ ^[0-9]+$ && "$candidate_sha" =~ ^[0-9a-f]{40}$ ]] || continue
        root=$(mktemp -d "$RUNNER_TEMP/forecastph-artifact-${candidate_id}.XXXXXX") || return 1
        if ! gh run download "$candidate_id" --repo "$GITHUB_REPOSITORY" \
            --name forecastph-backend-artifacts --dir "$root"; then
            echo "Run $candidate_id has no downloadable production artifact; checking older runs."
            rm -rf -- "$root"
            continue
        fi
        original_id="$candidate_id"
        source_commit="$candidate_sha"
        if [[ "$workflow" == renew_production_artifact.yml ]]; then
            # Never trust provenance solely because it appears in a copied manifest.
            if ! origin=$(python - "$root/production_manifest.json" <<'PY'
import json, re, sys
with open(sys.argv[1], encoding="utf-8") as source:
    manifest = json.load(source)
run, commit = manifest["run_id"], manifest["source_commit"]
if not re.fullmatch(r"[0-9]+", run) or not re.fullmatch(r"[0-9a-f]{40}", commit):
    raise ValueError("Invalid original training identity")
print(f"{run}\t{commit}")
PY
            ); then
                rm -rf -- "$root"
                continue
            fi
            IFS=$'\t' read -r original_id source_commit <<< "$origin"
            if ! origin=$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$original_id" \
                --jq '[.path, .head_branch, .head_sha, .conclusion] | @tsv') ||
                [[ "$origin" != ".github/workflows/train_models.yml"$'\t'"$TARGET_BRANCH"$'\t'"$source_commit"$'\t'success ]]; then
                echo "Renewal $candidate_id does not match a successful original training run."
                rm -rf -- "$root"
                continue
            fi
        fi
        if validate_candidate "$root" "$original_id" "$source_commit"; then
            {
                echo "artifact_root=$root"
                echo "run_id=$original_id"
                echo "source_commit=$source_commit"
            } >> "$GITHUB_OUTPUT"
            return 0
        fi
        echo "Run $candidate_id did not contain a valid Phase 14 package; checking older runs."
        rm -rf -- "$root"
    done <<< "$candidates"
    return 1
}

if select_from_workflow train_models.yml || select_from_workflow renew_production_artifact.yml; then
    exit 0
fi

echo "No valid Phase 14 production model artifact exists. Run PSE Fresh Model Training manually first." >&2
exit 1
