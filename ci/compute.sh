#!/usr/bin/env bash
set -euo pipefail
[[ "$GITHUB_RUN_ATTEMPT" == 1 && "$GITHUB_REF" == refs/heads/main ]]
[[ "$1" =~ ^(0[0-9]|10)$ ]]
slot="$1"
umask 077
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
printf '%s\n' "$EXCHANGE_KEY" > "$work/key"
unset EXCHANGE_KEY
repository="$EXCHANGE_REPOSITORY"
baseline="$EXCHANGE_COMMIT"
unset EXCHANGE_REPOSITORY EXCHANGE_COMMIT
export GIT_SSH_COMMAND="ssh -i $work/key -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$PWD/ci/github_known_hosts"
export GIT_AUTHOR_NAME='Hosted compute' GIT_AUTHOR_EMAIL='compute@users.noreply.github.com'
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export OPENBLAS_NUM_THREADS=1 OMP_NUM_THREADS=1 MKL_NUM_THREADS=1 NUMEXPR_NUM_THREADS=1
export PYTHONHASHSEED=0 TZ=UTC
{
    git init -q "$work/run" &&
    cd "$work/run" &&
    git remote add upstream "$repository" &&
    git fetch -q --depth 1 upstream refs/heads/inputs &&
    [[ "$(git rev-parse FETCH_HEAD)" == "$baseline" ]] &&
    git checkout -q --detach "$baseline" &&
    claim="$(printf 'slot=%s run=%s\n' "$slot" "$GITHUB_RUN_ID" | git commit-tree 'HEAD^{tree}' -p HEAD)" &&
    git push -q --force-with-lease="refs/heads/claim-$slot:" upstream "$claim:refs/heads/claim-$slot"
} >"$work/transport.log" 2>&1 || { echo 'Private input or one-attempt claim check failed.'; exit 1; }
set +e
(
    set -e
    echo '556b75b42081783f429b79bf89156eff2afa427f7df22f3592784e22d1fb3dee  core.tar.gz' | sha256sum -c
    tar -xzf core.tar.gz
    (cd input_frozen && sha256sum -c SHA256SUMS)
    shard="$(sed -n "$((10#$slot + 1))p" aliases.txt)"
    test -n "$shard"
    python3 -B p4_stage_a/shard_run.py "$shard"
) >"$work/execution.log" 2>&1
scientific_status=$?
set -e
{
    mkdir -p p4_evidence "$work/upload"
    cp "$work/execution.log" "$work/transport.log" p4_evidence/
    printf '{"run_id":%s,"slot":"%s","private_input_commit":"%s","workflow_commit":"%s","exit_status":%s}\n' "$GITHUB_RUN_ID" "$slot" "$baseline" "$GITHUB_SHA" "$scientific_status" > p4_evidence/hosted_transport.json
    tar -czf "$work/evidence.tar.gz" p4_evidence
    (cd "$work" && sha256sum evidence.tar.gz) > "$work/upload/SHA256SUMS"
    split -b 25m -d "$work/evidence.tar.gz" "$work/upload/evidence.part-"
    export GIT_INDEX_FILE="$work/results-index"
    git --work-tree="$work/upload" add -A
    tree="$(git write-tree)"
    commit="$(echo "Hosted results $slot" | git commit-tree "$tree")"
    git push -q --force-with-lease="refs/heads/result-$slot:" upstream "$commit:refs/heads/result-$slot"
} >/dev/null 2>&1 || { echo 'Private result transfer failed.'; exit 1; }
echo 'Private receipt bundle transferred.'
exit "$scientific_status"
