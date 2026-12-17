#!/usr/bin/env bash
# Prepare a customer's own Google Cloud project for a Nyaya Setu Type 3 VM.
#
# Run this once, in the customer's project, signed in as someone who can grant
# IAM there (Project Owner, or a role with resourcemanager.projects.setIamPolicy
# plus iam.roles.create). It creates one service account, one impersonation
# grant for the Nyaya Setu worker, and six custom roles: five condition-restricted
# to ns-* resources, and one project-scoped role that lets the deployment give a
# firm's own VM identity roles/aiplatform.user. It creates no VM, no secret, and
# no key.
#
#   ./setup-customer-project.sh --project medha-law-prod
#   ./setup-customer-project.sh --project medha-law-prod --zone asia-south1-b --dry-run
#
# Idempotent: running it again changes nothing that already matches.
set -euo pipefail

PROJECT=''
REGION='asia-south1'
ZONE=''
DEPLOYER_ID='ns-deployer'
WORKER='ns-type3-worker@main-i59jif.iam.gserviceaccount.com'
DRY_RUN=0
ASSUME_YES=0

usage() {
  cat <<'USAGE'
Usage: setup-customer-project.sh --project PROJECT [options]

  --project ID        the customer's GCP project ID (required)
  --region REGION     region to authorise (default asia-south1)
  --zone ZONE         zone to authorise (default <region>-a)
  --deployer ID       service account ID to create (default ns-deployer)
  --worker EMAIL      Nyaya Setu worker identity to grant impersonation to
  --dry-run           print every change, make none
  --yes               do not ask for confirmation
  -h, --help          this text

The region and zone become the only placement the deployment is allowed to use.
The console must be told the same region and zone.
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --project) PROJECT="${2:-}"; shift 2 ;;
    --region) REGION="${2:-}"; shift 2 ;;
    --zone) ZONE="${2:-}"; shift 2 ;;
    --deployer) DEPLOYER_ID="${2:-}"; shift 2 ;;
    --worker) WORKER="${2:-}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

say() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }

run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '  would run: gcloud %s\n' "$*"
    return 0
  fi
  gcloud "$@"
}

[ -n "$PROJECT" ] || { usage >&2; die '--project is required'; }
case "$PROJECT" in
  main-i59jif) die "that is the Nyaya Setu project; customer-owned deployments must use the customer's own project" ;;
esac
printf '%s' "$PROJECT" | grep -Eq '^[a-z][a-z0-9-]{4,28}[a-z0-9]$' \
  || die "not a GCP project ID: '$PROJECT'"
printf '%s' "$REGION" | grep -Eq '^[a-z]{2,}(-[a-z]+)+[0-9]$' || die "not a GCP region: '$REGION'"
[ -n "$ZONE" ] || ZONE="$REGION-a"
printf '%s' "$ZONE" | grep -Eq '^[a-z]{2,}(-[a-z]+)+[0-9]-[a-z]$' || die "not a GCP zone: '$ZONE'"
case "$ZONE" in "$REGION"-*) ;; *) die "zone $ZONE is not in region $REGION" ;; esac
printf '%s' "$DEPLOYER_ID" | grep -Eq '^[a-z][a-z0-9-]{4,28}[a-z0-9]$' || die "not a service account ID: '$DEPLOYER_ID'"
printf '%s' "$WORKER" | grep -Eq '^[a-z][a-z0-9-]{4,28}[a-z0-9]@[a-z][a-z0-9-]{4,28}[a-z0-9]\.iam\.gserviceaccount\.com$' \
  || die "not a service account email: '$WORKER'"

DEPLOYER_EMAIL="$DEPLOYER_ID@$PROJECT.iam.gserviceaccount.com"
WORKER_MEMBER="serviceAccount:$WORKER"
DEPLOYER_MEMBER="serviceAccount:$DEPLOYER_EMAIL"
# The verifier reads this line from the service account description and refuses a
# deployment in any other region or zone.
DESCRIPTION="Nyaya Setu deployment identity (authorised region $REGION, zone $ZONE)"

command -v gcloud >/dev/null 2>&1 || die 'gcloud is not installed'
ACTIVE_ACCOUNT="$(gcloud config get-value account 2>/dev/null | tr -d '\r')"
[ -n "$ACTIVE_ACCOUNT" ] && [ "$ACTIVE_ACCOUNT" != '(unset)' ] || die 'gcloud is not signed in; run: gcloud auth login'

say "Project:        $PROJECT"
say "Region / zone:  $REGION / $ZONE"
say "Deployment SA:  $DEPLOYER_EMAIL"
say "Nyaya Setu SA:  $WORKER"
say "Signed in as:   $ACTIVE_ACCOUNT"
[ "$DRY_RUN" -eq 1 ] && say 'DRY RUN: no changes will be made.'

STATE="$(gcloud projects describe "$PROJECT" --format='value(lifecycleState)' 2>/dev/null || true)"
[ "$STATE" = 'ACTIVE' ] || die "project $PROJECT is not readable and ACTIVE (got '${STATE:-nothing}'); check the ID and your access"

BILLING="$(gcloud billing projects describe "$PROJECT" --format='value(billingEnabled)' 2>/dev/null || echo unknown)"
if [ "$BILLING" != 'True' ] && [ "$BILLING" != 'true' ]; then
  say ''
  say "WARNING: billing looks ${BILLING:-unknown} on $PROJECT. The VM cannot start without a billing account."
fi

if [ "$ASSUME_YES" -ne 1 ] && [ "$DRY_RUN" -ne 1 ]; then
  printf '\nType the project ID to continue: '
  read -r CONFIRM
  [ "$CONFIRM" = "$PROJECT" ] || die 'aborted'
fi

step '1. Enable the APIs the deployment uses'
APIS='compute.googleapis.com secretmanager.googleapis.com iam.googleapis.com iamcredentials.googleapis.com serviceusage.googleapis.com cloudresourcemanager.googleapis.com'
run services enable $APIS --project="$PROJECT" --quiet

step '2. Create the deployment service account'
if gcloud iam service-accounts describe "$DEPLOYER_EMAIL" --project="$PROJECT" >/dev/null 2>&1; then
  say "  $DEPLOYER_EMAIL already exists"
  run iam service-accounts update "$DEPLOYER_EMAIL" \
    --project="$PROJECT" \
    --description="$DESCRIPTION" \
    --display-name='Nyaya Setu deployment' \
    --quiet
else
  run iam service-accounts create "$DEPLOYER_ID" \
    --project="$PROJECT" \
    --display-name='Nyaya Setu deployment' \
    --description="$DESCRIPTION" \
    --quiet
fi

# Custom roles, mirroring scripts/bootstrap-type3.ps1 but scoped to this project
# and this zone. Storage is absent on purpose: Terraform state stays in the Nyaya
# Setu bucket and is read with the worker's own identity, so the customer's
# project gets no storage role at all.
role_permissions() {
  case "$1" in
    nsCustomerServices)
      echo 'serviceusage.services.get,serviceusage.services.enable,serviceusage.services.list,resourcemanager.projects.get' ;;
    nsCustomerSecrets)
      echo 'secretmanager.secrets.create,secretmanager.secrets.get,secretmanager.secrets.delete,secretmanager.secrets.getIamPolicy,secretmanager.secrets.setIamPolicy' ;;
    nsCustomerServiceAccounts)
      echo 'iam.serviceAccounts.create,iam.serviceAccounts.get,iam.serviceAccounts.delete,iam.serviceAccounts.actAs' ;;
    nsCustomerCompute)
      echo 'compute.instances.create,compute.instances.get,compute.instances.delete,compute.instances.setMetadata,compute.instances.setServiceAccount,compute.instances.setTags,compute.disks.create,compute.disks.get,compute.disks.delete,compute.disks.use,compute.firewalls.create,compute.firewalls.get,compute.firewalls.update,compute.firewalls.delete,compute.networks.get,compute.networks.use,compute.networks.useExternalIp,compute.subnetworks.get,compute.subnetworks.use,compute.subnetworks.useExternalIp' ;;
    nsCustomerComputeLookup)
      echo 'compute.projects.get,compute.firewalls.list,compute.zones.get,compute.machineTypes.get,compute.images.get,compute.zoneOperations.get,compute.globalOperations.get' ;;
    nsCustomerIamBindings)
      echo 'resourcemanager.projects.getIamPolicy,resourcemanager.projects.setIamPolicy' ;;
    *) return 1 ;;
  esac
}

role_title() {
  case "$1" in
    nsCustomerServices) echo 'Nyaya Setu customer deployment: service usage' ;;
    nsCustomerSecrets) echo 'Nyaya Setu customer deployment: firm secret lifecycle' ;;
    nsCustomerServiceAccounts) echo 'Nyaya Setu customer deployment: firm VM service accounts' ;;
    nsCustomerCompute) echo 'Nyaya Setu customer deployment: firm compute' ;;
    nsCustomerComputeLookup) echo 'Nyaya Setu customer deployment: compute lookups' ;;
    nsCustomerIamBindings) echo 'Nyaya Setu customer deployment: firm VM Vertex AI role' ;;
  esac
}

step '3. Create the custom roles'
for ROLE in nsCustomerServices nsCustomerSecrets nsCustomerServiceAccounts nsCustomerCompute nsCustomerComputeLookup nsCustomerIamBindings; do
  if gcloud iam roles describe "$ROLE" --project="$PROJECT" >/dev/null 2>&1; then
    say "  $ROLE already exists (left as it is; review it if permissions changed)"
  else
    say "  creating $ROLE"
    run iam roles create "$ROLE" \
      --project="$PROJECT" \
      --title="$(role_title "$ROLE")" \
      --description='Managed for a Nyaya Setu Type 3 deployment. Least privilege, this project only.' \
      --permissions="$(role_permissions "$ROLE")" \
      --stage=GA \
      --quiet
  fi
done

secret_cond="resource.type == 'secretmanager.googleapis.com/Secret' && resource.name.startsWith('projects/$PROJECT/secrets/') && resource.name.endsWith('-base-env')"
sa_cond="resource.name.startsWith('projects/$PROJECT/serviceAccounts/ns-') && resource.name.endsWith('-vm@$PROJECT.iam.gserviceaccount.com')"
compute_cond="(resource.type == 'compute.googleapis.com/Instance' && resource.name.startsWith('projects/$PROJECT/zones/$ZONE/instances/ns-')) || (resource.type == 'compute.googleapis.com/Disk' && resource.name.startsWith('projects/$PROJECT/zones/$ZONE/disks/ns-')) || (resource.type == 'compute.googleapis.com/Firewall' && resource.name.startsWith('projects/$PROJECT/global/firewalls/') && (resource.name.endsWith('-web') || resource.name.endsWith('-ssh-iap'))) || (resource.type == 'compute.googleapis.com/Network' && resource.name == 'projects/$PROJECT/global/networks/default')"
lookup_cond="(resource.name == 'projects/$PROJECT') || ((resource.type == 'compute.googleapis.com/Zone' || resource.type == 'compute.googleapis.com/MachineType') && resource.name.startsWith('projects/$PROJECT/zones/$ZONE')) || (resource.type == 'compute.googleapis.com/Image' && (resource.name == 'projects/ubuntu-os-cloud/global/images/ubuntu-2204-lts' || resource.name == 'projects/ubuntu-os-cloud/global/images/family/ubuntu-2204-lts')) || (resource.type == 'compute.googleapis.com/ZoneOperation' && resource.name.startsWith('projects/$PROJECT/zones/$ZONE/operations/')) || (resource.type == 'compute.googleapis.com/GlobalOperation' && resource.name.startsWith('projects/$PROJECT/global/operations/')) || (resource.type == 'compute.googleapis.com/Firewall' && resource.name == 'projects/$PROJECT/global/firewalls')"

binding() { # role condition title
  local role="$1" cond="$2" title="$3"
  if [ -n "$cond" ]; then
    run projects add-iam-policy-binding "$PROJECT" \
      --member="$DEPLOYER_MEMBER" \
      --role="projects/$PROJECT/roles/$role" \
      --condition="expression=$cond,title=$title" \
      --quiet
  else
    run projects add-iam-policy-binding "$PROJECT" \
      --member="$DEPLOYER_MEMBER" \
      --role="projects/$PROJECT/roles/$role" \
      --quiet
  fi
}

step '4. Grant the roles to the deployment service account'
binding nsCustomerServices '' 'Nyaya Setu services'
binding nsCustomerSecrets "$secret_cond" 'Nyaya Setu firm base.env secrets only'
binding nsCustomerServiceAccounts "$sa_cond" 'Nyaya Setu firm VM service accounts only'
binding nsCustomerCompute "$compute_cond" 'Nyaya Setu firm compute in the authorised zone only'
binding nsCustomerComputeLookup "$lookup_cond" 'Nyaya Setu compute lookups in the authorised zone only'
# Needed to give each firm's own VM identity roles/aiplatform.user. The
# condition limits it to this project's policy, but this is still project IAM
# authority: a compromised deployment identity could grant itself broader
# roles. Read the trust note in docs/TYPE3-CUSTOMER-OWNED-GCP.md before you
# accept it, and remove this one binding if you would rather grant the VM role
# yourself after each deployment.
binding nsCustomerIamBindings "resource.name == 'projects/$PROJECT'" 'Nyaya Setu firm VM Vertex AI role in this project'

step '5. Let the Nyaya Setu worker impersonate this one account'
run iam service-accounts add-iam-policy-binding "$DEPLOYER_EMAIL" \
  --project="$PROJECT" \
  --member="$WORKER_MEMBER" \
  --role='roles/iam.serviceAccountTokenCreator' \
  --quiet

step 'Done'
say ''
say 'Paste these into the Nyaya Setu console, on the customer-owned GCP form:'
say ''
say "  Project ID:        $PROJECT"
say "  Service account:   $DEPLOYER_EMAIL"
say "  Region:            $REGION"
say "  Zone:              $ZONE"
say ''
say 'Then press "Verify GCP access". IAM changes can take a minute or two to apply.'
say 'No key file was created. Nyaya Setu mints short-lived tokens for the account above, and nothing else.'
