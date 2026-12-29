#!/usr/bin/env bash
# Put a backup back into the local hub's OpenBao.
#
#   openbao-restore.sh            list the backups, change nothing
#   openbao-restore.sh <backup>   back up what is there now, then replace every value and rule with that backup
#
# To undo a restore, restore the backup it made first. OpenBao refuses a damaged backup, or one made with another key.
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"
HUB="$(yq '.clusters[] | select(.provider == "kind" and .role == "mgmt") | .cluster' "$infra/platform/inventory/clusters.yaml")"
hk() { kubectl --context "kind-$HUB" -n openbao "$@"; }
from="${1:-}"; job="openbao-restore-$RANDOM"
[[ -z "$from" || "$from" =~ ^[0-9TZ-]+\.snap$ ]] || { echo "error: not a backup's name: $from" >&2; exit 1; }

finish() { # <job>: wait for it and show what it said
  for _ in $(seq 60); do
    state="$(hk get job "$1" -o jsonpath='{.status.conditions[?(@.status=="True")].type}')"
    case "$state" in *Complete*) break ;; *Failed*) hk logs "job/$1" --all-containers >&2; echo "error: $1 failed" >&2; exit 1 ;; esac
    sleep 2
  done
  case "$state" in *Complete*) hk logs "job/$1" ;; *) echo "error: $1 isn't done after 2 minutes" >&2; exit 1 ;; esac
}
# Same images, storage settings and limits as the backup, so only the commands differ.
start() { # <job> <command for the storage client> [<command for OpenBao>]
  hk get cronjob openbao-backup -o yaml | JOB="$1" AWS="$2" BAO="${3:-true}" yq '
    .spec.jobTemplate.spec.template as $t | {"apiVersion": "batch/v1", "kind": "Job",
      "metadata": {"name": strenv(JOB), "namespace": "openbao"}, "spec": {"backoffLimit": 0, "ttlSecondsAfterFinished": 600, "template": $t}}
    | .spec.template.spec |= (.initContainers[0] as $bao | .containers[0] as $aws
      | .initContainers = [$aws | .command = ["sh", "-ec", strenv(AWS)]]
      | .containers = [$bao | .command = ["sh", "-ec", strenv(BAO)] | .env += [{"name": "BAO_TOKEN", "value": "local-only"}]])' | hk apply -f - >/dev/null
}

bucket=s3://stonekey-local-openbao-backups
if [ -z "$from" ]; then
  start "$job" "aws s3 ls $bucket"; finish "$job" >/dev/null; hk logs "job/$job" -c upload; exit 0
fi
hk create job "$job-first" --from=cronjob/openbao-backup >/dev/null
finish "$job-first"
start "$job" "aws s3 cp --no-progress $bucket/$from /work/in.snap" "bao operator raft snapshot restore /work/in.snap"
finish "$job"
echo "restored $from. If a cluster was made again since, run: make register CLUSTER=<cluster>"
