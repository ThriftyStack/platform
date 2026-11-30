#!/usr/bin/env bash
# Server-side dry-run of manifests from ops/mgmt-render.rb.
# kubectl diff exit 1 means the live objects differ; that is reported, not failed.
# kubectl apply is only invoked with --dry-run=server. The ci-dry-run admission
# policy denies the same request when dryRun is not set.
# --force-conflicts matches Argo CD v3.5.3, which sets ForceConflicts for every
# server-side apply. Webhook caBundles and ProviderConfig headers stay owned by
# their controllers; a dry-run without the flag reports those as conflicts.
set -euo pipefail
set +x

manifest_dir=${1:?manifest directory}
summary=${2:?summary file}
: "${KUBECONFIG:?KUBECONFIG must point at the ci-dry-run kubeconfig}"

record() {
  printf '%s\n' "$1" >> "$summary"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '%s\n' "$1" >> "$GITHUB_STEP_SUMMARY"
  fi
}

record_block() {
  local body
  body=$(printf '%s\n' "$1" | python3 -c 'import sys; sys.stdout.write(sys.stdin.read().replace("```", "` ` `"))')
  record '```'
  record "$body"
  record '```'
}

: > "$summary"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0

record '## Management server-side dry-run'
record ''
record 'Advisory. A failure here does not block the pull request. Secret documents were excluded before kubectl ran.'
record ''

if ! kubectl version --output=json >"$work/version.json" 2>"$work/version.err"; then
  record 'The management API did not return a version. The token may be expired, the CA may be wrong, or WARP may not be routing to 10.0.10.83.'
  record_block "$(head -n 20 "$work/version.err")"
  exit 1
fi

server_version=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["serverVersion"]["gitVersion"])' "$work/version.json")
record "Server version: \`${server_version}\`."
python3 - "$server_version" <<'PY' || record 'ValidatingAdmissionPolicy needs Kubernetes 1.30 or newer. This server is older, so ci-dry-run-only is not enforced.'
import sys
version = sys.argv[1].lstrip("v").split(".")
major, minor = int(version[0]), int(version[1])
sys.exit(0 if (major, minor) >= (1, 30) else 1)
PY
record ''

if [ -s "${manifest_dir}/skipped.txt" ]; then
  record 'Skipped sources:'
  while IFS= read -r line; do
    record "- ${line}"
  done < "${manifest_dir}/skipped.txt"
  record ''
fi

excluded=$(sed -n 's/^excluded_secrets=//p' "${manifest_dir}/stats.txt")
record "Excluded Secret documents: ${excluded:-0}."
record ''

while IFS= read -r app || [ -n "${app}" ]; do
  [ -n "${app}" ] || continue
  file="${manifest_dir}/${app}.yaml"
  record "### ${app}"
  if [ ! -s "$file" ]; then
    record 'No non-Secret objects.'
    record ''
    continue
  fi
  if grep -E '^kind:[[:space:]]*Secret[[:space:]]*$' "$file" >/dev/null; then
    echo "refusing to dry-run ${app}: manifest contains a Secret" >&2
    exit 1
  fi

  set +e
  timeout --foreground 90 kubectl diff --server-side --force-conflicts --field-manager=argocd-controller --filename="$file" >"$work/diff.out" 2>"$work/diff.err"
  diff_code=$?
  timeout --foreground 90 kubectl apply --server-side --dry-run=server --force-conflicts --field-manager=argocd-controller --filename="$file" >"$work/apply.out" 2>"$work/apply.err"
  apply_code=$?
  set -e

  if [ "$diff_code" -eq 0 ]; then
    record 'Diff: no changes.'
  elif [ "$diff_code" -eq 1 ]; then
    record 'Diff: live objects would change.'
    record_block "$(head -n 40 "$work/diff.out")"
  else
    fail=1
    record "Diff failed (exit ${diff_code})."
    record_block "$(head -n 40 "$work/diff.err")"
    echo "::error title=dry-run ${app}::kubectl diff failed"
  fi

  if [ "$apply_code" -eq 0 ]; then
    record 'Server-side dry-run: accepted.'
    if [ -s "$work/apply.err" ]; then
      record_block "$(head -n 20 "$work/apply.err")"
    fi
  else
    fail=1
    record "Server-side dry-run failed (exit ${apply_code})."
    record_block "$(head -n 20 "$work/apply.out"; head -n 20 "$work/apply.err")"
    echo "::error title=dry-run ${app}::server-side dry-run was rejected"
  fi
  record ''
done < "${manifest_dir}/order.txt"

if [ "$fail" -ne 0 ]; then
  record 'One or more applications failed the server-side dry-run. This check is advisory.'
  exit 1
fi
record 'Every rendered non-Secret manifest was accepted by the API.'
