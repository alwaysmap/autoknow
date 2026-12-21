#!/usr/bin/env bash
# Decommission an AutoKnow instance with Terraform. Human-run, like apply.
#
#   npm run infra:teardown                 # INSTANCE=alwaysmap by default
#
# Why this is not just `npm run infra:destroy`: the remote state lives in a bucket
# INSIDE the project being destroyed (main.tf, google_storage_bucket.tfstate). A plain
# destroy would try to delete the bucket that holds its own state (force_destroy =
# false, versioned, so it fails half-way) and, once the project is gone, would have
# nowhere to write its final state. So the sequence is:
#
#   1. Pull the live state into a local archive folder (outside the repo: it holds
#      generated secrets such as the DB password, so it must never be committed).
#   2. Migrate the backend to that local file via a temporary *_override.tf, so the
#      destroy no longer depends on the bucket.
#   3. Drop the state bucket (and its IAM binding) from state. It goes away with the
#      project, and the archive keeps a copy of the state either way.
#   4. Plan a destroy to a file, show it, require the project id typed back, apply it.
#
# What the destroy removes: everything in infra/terraform — the GCP project itself
# (deletion_policy = "DELETE"; Google keeps it recoverable for 30 days with
# `gcloud projects undelete`), plus the two Workspace groups (autoknow@,
# autoknow-contrib@), which live outside the project and are NOT recoverable that way.
# Cloud SQL is deleted as its own resource before the project, so its data is gone for
# good: export it first if you want a copy.
set -euo pipefail
cd "$(dirname "$0")/../.."

INSTANCE="${INSTANCE:-alwaysmap}"
TF_DIR="infra/terraform"
TFVARS="instances/${INSTANCE}.tfvars"
PROJECT_ID="$(sed -n 's/^project_id[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "${TF_DIR}/${TFVARS}")"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
ARCHIVE_DIR="${TEARDOWN_ARCHIVE_DIR:-${HOME}/autoknow-teardown}/${INSTANCE}-${STAMP}"
OVERRIDE="${TF_DIR}/zz_teardown_override.tf"

[ -n "$PROJECT_ID" ] || { echo "teardown: no project_id in ${TF_DIR}/${TFVARS}" >&2; exit 1; }

# Same identity trap as terraform.sh: never run as the app's service account.
unset GOOGLE_APPLICATION_CREDENTIALS GOOGLE_CREDENTIALS GOOGLE_OAUTH_ACCESS_TOKEN

mkdir -p "$ARCHIVE_DIR"
chmod 700 "$ARCHIVE_DIR"

# 1. Archive the live state. terraform.sh asserts the human @alwaysmap.com identity and
#    initialises the GCS backend (its banner goes to stdout, so it is not the pull).
umask 077
scripts/infra/terraform.sh version >/dev/null
terraform -chdir="$TF_DIR" state pull > "${ARCHIVE_DIR}/pre-teardown.tfstate"
[ -s "${ARCHIVE_DIR}/pre-teardown.tfstate" ] || { echo "teardown: state pull came back empty" >&2; exit 1; }
echo "teardown: state archived to ${ARCHIVE_DIR}/pre-teardown.tfstate"

# 2. Move the backend to a local file for the rest of the run.
cleanup() { rm -f "$OVERRIDE"; }
trap cleanup EXIT
cat > "$OVERRIDE" <<HCL
# Temporary, written by scripts/infra/teardown.sh and removed when it exits.
terraform {
  backend "local" {
    path = "${ARCHIVE_DIR}/terraform.tfstate"
  }
}
HCL
terraform -chdir="$TF_DIR" init -input=false -migrate-state -force-copy >/dev/null
echo "teardown: backend migrated to ${ARCHIVE_DIR}/terraform.tfstate"

# 3. The state bucket leaves with the project; Terraform must not try to empty it.
for addr in google_storage_bucket_iam_member.ci_state google_storage_bucket.tfstate; do
  if terraform -chdir="$TF_DIR" state list | grep -qx "$addr"; then
    terraform -chdir="$TF_DIR" state rm "$addr"
  fi
done

# 4. Plan, show, confirm, apply.
terraform -chdir="$TF_DIR" plan -destroy -input=false -var-file="$TFVARS" \
  -out="${ARCHIVE_DIR}/destroy.tfplan"
terraform -chdir="$TF_DIR" show -no-color "${ARCHIVE_DIR}/destroy.tfplan" \
  > "${ARCHIVE_DIR}/destroy-plan.txt"
echo
echo "teardown: plan saved to ${ARCHIVE_DIR}/destroy-plan.txt"
printf 'Type the project id (%s) to destroy it, anything else to stop: ' "$PROJECT_ID"
read -r answer
if [ "$answer" != "$PROJECT_ID" ]; then
  echo "teardown: stopped. Nothing was destroyed." >&2
  echo "  The backend is now local (${ARCHIVE_DIR}/terraform.tfstate). To return to GCS:" >&2
  echo "  terraform -chdir=${TF_DIR} init -migrate-state -backend-config=instances/${INSTANCE}.backend.hcl" >&2
  echo "  (then re-import google_storage_bucket.tfstate and its IAM member, or restore pre-teardown.tfstate)" >&2
  exit 1
fi
terraform -chdir="$TF_DIR" apply -input=false "${ARCHIVE_DIR}/destroy.tfplan"

cat <<MSG

teardown: done. Left for a human:
  - Delete the autoknow CNAME (-> ghs.googlehosted.com) in Squarespace DNS for alwaysmap.com.
  - Archive the GitHub repo so no workflow can run against the deleted project.
  - Keep ${ARCHIVE_DIR} somewhere private; it holds the old state (with secrets).
  - Changed your mind within 30 days? gcloud projects undelete ${PROJECT_ID}
    (Cloud SQL data and the Workspace groups do not come back that way).
MSG
