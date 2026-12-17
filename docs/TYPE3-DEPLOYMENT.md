# Deploying a firm on its own VM (Type 3)

Type 3 gives one firm its own Compute Engine VM, its own `base.env` secret, its own service account, its own Terraform state prefix, and its own URL. Nothing is shared with another firm, and nothing in this document changes Type 1 or Type 2.

Read it top to bottom the first time. Each command says where it runs:

- **[local]** your Windows machine, in PowerShell
- **[central VM]** the console server, in bash
- **[worker]** a shell inside the worker container
- **[firm VM]** the firm's own VM, reached over IAP, in bash

Replace the placeholders: `<firm id>` (PocketBase record id), `<slug>` (the firm's address, e.g. `acme`), `<ip-dashes>` (the public IP with dots as dashes, e.g. `34-93-12-7`), `<project>` (only for customer-owned deployments).

## 1. How a Type 3 deployment works

Five services run on the firm VM, all from `deploy/nyayasetu/firm.compose.yml`, with one reverse proxy outside that project:

| Service | What it is |
|---|---|
| `pocketbase` | the firm's own PocketBase database |
| `engine` | the Node engine that talks to the models |
| `gotenberg` | the document converter the app renders with |
| `voice` | the voice gateway (Gemini Live on Vertex AI) |
| `app` | the Next.js application |

`councilgpt-traefik-1` is started by the startup script as a separate container. It terminates TLS for the firm's domain and routes `/` to the app and `/voice/` to the voice gateway, without stripping the prefix.

The path from a form to a working URL:

1. The console form saves a firm with `deployment_type = type3`, `cloud_provider = gcp`, its project, zone, machine type, disk, and `terraform_state_prefix = nyayasetu/type3/<firm id>`, then queues one `type3_apply` job in PocketBase (`ns_jobs`).
2. The worker (`deploy/nyayasetu/terraform-worker/`) polls every `TYPE3_POLL_MS` (5 s by default), verifies the job and firm itself, and takes a GCS lock on the firm's state prefix.
3. Terraform runs in two phases. Phase 1 (`create_firm_vm=false`) targets only the Secret Manager IAM bindings, which creates the firm secret container and the firm VM service account. The worker then copies the source `base.env` payload into that secret, server-side, and verifies an enabled version exists.
4. Phase 2 (`create_firm_vm=true`) enables Vertex AI if needed, grants the VM's service account `roles/aiplatform.user`, and creates the VM, its firewall rules and the secret accessor binding.
5. On first boot the startup script reads `base.env` from Secret Manager with the VM's attached service account, installs Docker, clones the repository at `TYPE3_GIT_REF`, writes the ADC marker, builds the five images, and runs `./ns provision`.
6. The containers start. The voice gateway gets its Google token through Application Default Credentials (ADC) from the metadata server: there is no key file on the VM, and `firm.type3.compose.yml` removes the key mount that Type 1 and Type 2 use.
7. The startup script waits for the app and for `https://<slug>.<ip-dashes>.sslip.io/voice/healthz` to report `credentials: ok`, then writes `/opt/nyayasetu/deployment-result.txt`.
8. The worker polls `https://<slug>.<ip-dashes>.sslip.io/api/version` **and** `/voice/healthz`. Only when both answer, with working credentials, does it mark the job `complete` and record the URL. Anything else ends in a named failure, never in success.

What is never written anywhere: key material, secret payloads, tokens. The worker has no Docker socket and no key file; each firm VM can read only its own secret; the source secret is copied server-side.

Customer-owned projects follow the same path in the customer's project, reached by impersonating their deployment service account. See [TYPE3-CUSTOMER-OWNED-GCP.md](TYPE3-CUSTOMER-OWNED-GCP.md) for that setup; the rest of this document applies to both owners.

## 2. Prerequisites

- A Google Cloud project for the deployment (`main-i59jif` for managed firms) and `gcloud` signed in as an account that can change IAM and enable APIs there.
- The console host: Docker, the console Compose project running, and `/opt/nyayasetu/console/.env`.
- The repository at the release you intend to deploy.
- Terraform 1.6 or newer locally only if you want to run the module by hand; the worker image carries its own pinned Terraform.
- A `base.env` for the firm, copied from the console server's `/opt/nyayasetu/base.env`, with real values for the model and mail settings. It must contain `GCP_PROJECT`, `VOICE_GCP_LOCATION`, `TRANSCRIBE_PROVIDER` and `TRANSCRIBE_GCP_LOCATION`; the startup script overrides the project with the VM's own project.

Check the account and project:

**[local]**

```powershell
gcloud auth list --filter=status:ACTIVE --format="value(account)"
gcloud config set project main-i59jif
gcloud config get-value project
```

Expected: your account, then `main-i59jif`. The bootstrap refuses any other project.

Free space matters on the firm VM: the first boot builds five images. The module's default disk is 100 GB; the console's default is 50 GB, which is the minimum the database, the worker and the app schema accept.

## 3. Project setup, once

Run from the repository root.

**[local]** Read-only check first; it changes nothing:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\bootstrap-type3.ps1 -PreflightOnly
```

Every line should be `[PASS]`. The script checks the source secret container exists, not that it has a version, and says so.

**[local]** Apply it:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\bootstrap-type3.ps1
```

It prints the plan, asks you to type `main-i59jif`, and ends with `Type 3 bootstrap completed.`

What it changes, and only this:

- six custom roles: `nsType3WorkerServices`, `nsType3SecretLifecycle`, `nsType3FirmVmServiceAccounts`, `nsType3FirmCompute`, `nsType3ComputeLookup`, `nsType3StateAccess`
- the worker's project grants, four of them restricted by IAM conditions
- one conditional grant on the state bucket, limited to `nyayasetu/type3/`
- the `ns-type3-source-base-env` secret container, if missing

It never creates a VM, runs Terraform, reads a secret payload, replaces an existing policy, or changes Type 1 or Type 2 resources.

Running it twice is safe **as long as the role in the script has not changed**. It refuses to modify an existing custom role whose permissions differ. That matters for this release: `nsType3WorkerServices` now also carries `resourcemanager.projects.getIamPolicy` and `resourcemanager.projects.setIamPolicy`, which the deployment needs to grant each firm VM `roles/aiplatform.user`. If the bootstrap stops with "already exists with different permissions", update the role, then re-run:

**[local]**

```powershell
gcloud iam roles update nsType3WorkerServices --project=main-i59jif `
  "--add-permissions=resourcemanager.projects.getIamPolicy,resourcemanager.projects.setIamPolicy"
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\bootstrap-type3.ps1
```

Other modes:

| Mode | Effect |
|---|---|
| `-ValidateOnly` | local checks only, no gcloud calls |
| `-DryRun` | prints the plan, no gcloud calls |
| `-PreflightOnly` | live read-only checks |
| `-Yes` | skips the typed confirmation, for automation |
| `-SourceSecretId` | overrides the secret name; must start with `ns-type3-` |

## 4. Required APIs

The worker's verifier checks these on the project before a customer-owned deployment is accepted, and the module enables Secret Manager and Vertex AI itself:

| API | Why |
|---|---|
| `compute.googleapis.com` | the VM, disk and firewall |
| `secretmanager.googleapis.com` | the firm's `base.env` |
| `iam.googleapis.com`, `iamcredentials.googleapis.com` | the VM service account and impersonation |
| `serviceusage.googleapis.com` | enabling the APIs above |
| `cloudresourcemanager.googleapis.com` | reading the project and its policy |
| `aiplatform.googleapis.com` | Vertex AI: voice, transcription, Gemini |

**[local]** Check them:

```powershell
gcloud services list --enabled --project=main-i59jif --format="value(config.name)" |
  Select-String -Pattern "compute|secretmanager|iam|iamcredentials|serviceusage|cloudresourcemanager|aiplatform"
```

Expected: every line above appears. `aiplatform` is enabled by the Terraform apply (`google_project_service.aiplatform`) and left on at destroy time, so another firm in the same project keeps working. If the deployment identity cannot enable APIs, Terraform fails with `terraform_operation_failed`; enable it by hand and retry:

**[local]**

```powershell
gcloud services enable aiplatform.googleapis.com --project=main-i59jif
```

## 5. The worker service account and its IAM

The worker runs as `ns-type3-worker@main-i59jif.iam.gserviceaccount.com`. It gets Google credentials from the VM it runs on (ADC), never from a key file, and it has no Docker socket.

**[local]** Confirm the identity and its grants:

```powershell
gcloud iam service-accounts describe ns-type3-worker@main-i59jif.iam.gserviceaccount.com --project=main-i59jif --format="value(email)"
gcloud projects get-iam-policy main-i59jif --flatten="bindings[].members" `
  --filter="bindings.members:ns-type3-worker@main-i59jif.iam.gserviceaccount.com" `
  --format="table(bindings.role,bindings.condition.title)"
```

Expected: the email, then the six `nsType3*` roles. Four carry a condition title; `nsType3WorkerServices` does not, and now includes the two project-IAM permissions described in section 3.

What the worker can do: enable services; create and read the firm's `*-base-env` secret; create and act as `ns-*-vm` service accounts; create instances, disks and firewalls in the authorised zone; read the compute lookups; read and write the state bucket under `nyayasetu/type3/`; and make project IAM bindings for the Vertex AI role. It cannot read a secret payload from another firm, touch Type 1 or Type 2 resources, or run anything outside its fixed `apply`, `destroy`, `status`, `verify` operations.

> `resourcemanager.projects.setIamPolicy` is broad by nature. It is granted because `google_project_iam_member` needs it, and it is scoped to this one project. Review that grant before using the worker in a project whose policy you do not control.

## 6. The firm VM service account, IAM and ADC

Each firm gets its own identity:

- account id: `ns-<slug with dashes removed, first 20 characters>-vm` in the deployment project
- examples: slug `acme` → `ns-acme-vm`; slug `type3-test` → `ns-type3test-vm`
- scope: `cloud-platform` (needed for Vertex AI; the grants below are what actually limit it)

Its grants, and nothing else:

| Grant | Where |
|---|---|
| `roles/secretmanager.secretAccessor` | the firm's own `<slug>-base-env` secret only |
| `roles/aiplatform.user` | the project, created by `google_project_iam_member.firm_vm_aiplatform` |

There is **no service-account JSON key on a Type 3 VM** and there must never be one.

How the containers authenticate:

- `lib.sh`'s `compose_firm` adds `deploy/nyayasetu/firm.type3.compose.yml` whenever `/opt/nyayasetu/.gcp-adc` exists. The startup script writes that marker before provisioning, so every later command for the firm (provision, upgrade, rollback, suspend, resume, destroy) uses it too, not just the first boot.
- The overlay sets `GOOGLE_APPLICATION_CREDENTIALS` to the empty string for `engine`, `voice` and `app`, and replaces the `/secrets/gcp.json` mount with `/dev/null`. An empty value is treated as "not set" by the Google client libraries, so they fall through to ADC; a path that does not exist would fail instead.
- Compose merges volumes by container path, so `engine_state` and the other volumes survive; only the key mount is replaced.
- The voice gateway builds `GoogleAuth` without `keyFile`, and reports what it found at `/voice/healthz`. The app's `lib/os/gcp.ts` tries a key file first and then the metadata server, so the same code still works on Type 1 and Type 2.

**Do not set `GOOGLE_APPLICATION_CREDENTIALS` to a path on a Type 3 VM.** The old dead `GCP_JSON_HOST_PATH` variable is gone; the overlay is what the containers actually receive.

## 7. The Terraform state bucket

One dedicated bucket for every Type 3 firm: `main-i59jif-nyayasetu-type3-state`. Each firm writes only under `nyayasetu/type3/<firm id>/`, holding `default.tfstate` and `worker.lock.json`.

**[local]** Confirm the bucket and the worker's conditional access:

```powershell
gcloud storage buckets describe gs://main-i59jif-nyayasetu-type3-state --format="value(name,location)"
gcloud storage ls gs://main-i59jif-nyayasetu-type3-state/nyayasetu/type3/
```

Expected: the bucket name and location, then one folder per firm id. The bucket is never exposed to a firm VM; a VM cannot write state and cannot read another firm's prefix.

## 8. The source `base.env` secret

One secret holds the shared application configuration: `ns-type3-source-base-env`, version `latest`. The worker reads it with its own identity and copies the payload into each firm's `<slug>-base-env`. Secret values never pass through Terraform variables, state, VM metadata, PocketBase, or logs.

**[local]** Load or rotate it, from your own machine:

```powershell
scp root@app.in.councilgpt.com:/opt/nyayasetu/base.env .\base.env.type3
gcloud secrets versions add ns-type3-source-base-env --project=main-i59jif --data-file=.\base.env.type3
Remove-Item .\base.env.type3
```

**[local]** Verify, without printing the payload:

```powershell
gcloud secrets versions list ns-type3-source-base-env --project=main-i59jif --format="table(name,state)"
```

Expected: one or more versions, the newest `ENABLED`. The payload is capped at 64 KiB by the worker.

A new source version affects **new** firms only. Section 17 covers existing ones.

## 9. Console environment

The console calls the worker for customer verification and fails closed without these settings.

**[central VM]** Edit `/opt/nyayasetu/console/.env` and add:

```bash
TYPE3_WORKER_URL=http://ns-console-terraform-worker:8798
TYPE3_WORKER_KEY=<the same 32+ character key the worker uses>
```

Then restart the console so the new values are read:

**[central VM]**

```bash
cd /opt/nyayasetu/console
docker compose up -d
docker compose logs --tail 20 console
```

Expected: the console starts without a configuration error, and a Type 3 form page shows no "worker not configured" warning. `TYPE3_WORKER_URL` may be omitted only if the default container name is used; the key never may.

## 10. Worker environment

The worker reads its settings from the shell or from an env file passed to Compose. The file must be readable only by root.

**[central VM]**

```bash
sudo install -m 600 /dev/null /opt/nyayasetu/console/type3-worker.env
sudo tee /opt/nyayasetu/console/type3-worker.env >/dev/null <<'ENV'
PB_ADMIN_EMAIL=admin@example.com
PB_ADMIN_PASSWORD=REPLACE_WITH_THE_CONSOLE_SUPERUSER_PASSWORD
TYPE3_WORKER_KEY=REPLACE_WITH_A_32_PLUS_CHARACTER_SECRET
TYPE3_WORKER_SERVICE_ACCOUNT_EMAIL=ns-type3-worker@main-i59jif.iam.gserviceaccount.com
TYPE3_TF_STATE_BUCKET=main-i59jif-nyayasetu-type3-state
TYPE3_LETSENCRYPT_EMAIL=ops@example.com
TYPE3_SOURCE_BASE_ENV_SECRET=projects/main-i59jif/secrets/ns-type3-source-base-env/versions/latest
TYPE3_GIT_REF=dev
TYPE3_MAX_ATTEMPTS=3
ENV
```

| Setting | Required | Meaning |
|---|---|---|
| `PB_ADMIN_EMAIL`, `PB_ADMIN_PASSWORD` | yes | worker-only PocketBase superuser |
| `TYPE3_WORKER_KEY` | yes | 32+ characters; HMAC for worker requests |
| `TYPE3_WORKER_SERVICE_ACCOUNT_EMAIL` | yes | the worker's own identity |
| `TYPE3_TF_STATE_BUCKET` | yes | the bucket from section 7 |
| `TYPE3_LETSENCRYPT_EMAIL` | yes | certificate contact |
| `TYPE3_SOURCE_BASE_ENV_SECRET` | yes for apply | source version resource name, never a payload |
| `TYPE3_GIT_REF` | optional | branch or tag the firm VM clones (default `dev`) |
| `TYPE3_MAX_ATTEMPTS` | optional | retry cap, default 3, maximum 10 |

Also supported, with defaults, if you need them: `TYPE3_POLL_MS` (5000, 1000-60000), `TYPE3_LEASE_MS` (120000, 30000-600000), `TYPE3_WORKER_ID`, `TYPE3_LISTEN_HOST` (0.0.0.0), `TYPE3_LISTEN_PORT` (8798). The Compose file pins host, port and `TYPE3_PB_URL`; leave them alone unless you know why.

`TYPE3_GIT_REF` must exist in the repository before you deploy. A missing ref fails at `git clone` on the VM and ends as `application_health_timeout`. Use a release tag for production.

## 11. Building and restarting the worker

The worker joins the console's private network `ns-console-type3`, which the console Compose project creates. Start the console first, once, or the worker refuses to start.

**[central VM]**, from the repository root (`/opt/nyayasetu/src`):

```bash
cd /opt/nyayasetu/src
sudo docker compose -f deploy/nyayasetu/terraform-worker/compose.yml \
  --env-file /opt/nyayasetu/console/type3-worker.env build
sudo docker compose -f deploy/nyayasetu/terraform-worker/compose.yml \
  --env-file /opt/nyayasetu/console/type3-worker.env up -d
```

Check it:

**[central VM]**

```bash
sudo docker ps --filter name=ns-console-terraform-worker --format "table({{.Status}},{{.Names}})"
sudo docker logs --tail 50 ns-console-terraform-worker
```

Expected: `healthy` and a log line containing `type3_worker_listening`. The health check is an unauthenticated `GET /healthz` inside the container.

After changing the worker image (a new release, or a change to `deploy/nyayasetu/terraform-worker/`), rebuild and `up -d` again. After changing only the env file, `up -d` recreates the container. A restart with a job in flight is safe: the lease expires after `TYPE3_LEASE_MS` and another attempt can take it.

## 12. Reading PocketBase job records

Jobs live in `ns_jobs`, firms in `ns_firms`. The console shows both; the helper prints them from the worker image.

**[central VM]**

```bash
sudo docker exec ns-console-terraform-worker node type3-firm.mjs --status <firm id>
```

Expected: the firm line, then one row per job with kind, status/phase, attempt count, and `last_error` when something failed.

Phases for an apply: `queued` → `init` → `plan` → `secret_upload` → `vm_starting` → `readiness` → `complete`. A destroy goes `queued` → `destroy` → `complete`.

**[central VM]** To follow one job's progress:

```bash
sudo docker logs -f ns-console-terraform-worker
```

Failure reasons are sanitized codes, never raw Terraform output or secret values: for example `voice_credentials_unavailable`, `voice_health_timeout`, `application_health_timeout`, `secret_version_missing`, `lease_lost`, `terraform_operation_failed`.

## 13. Onboarding a firm in the console

Open `https://nyayasetu.councilgpt.com/console/firms/new`.

1. Firm name and address. The address becomes the subdomain and the VM name.
2. Under **Where it runs**, pick **Its own VM**. Machine size (default `e2-standard-4`) and disk (default and minimum 50 GB) appear.
3. First admin, then the license. The license is applied when the VM finishes its first boot.
4. Press **Build its VM**. The page moves to the firm and follows the phases.

What the console writes: the firm record (Type 3, GCP, project, zone, machine type, disk, `terraform_state_prefix = nyayasetu/type3/<firm id>`) and one `type3_apply` job. The worker does the rest; nothing else has to be triggered.

From a terminal instead, when the form is unreachable:

**[worker]**

```bash
node type3-firm.mjs --sub acme --name "Acme Law" --admin-name "Acme Admin" --admin-email admin@acme.example
```

Optional: `--machine-type` (default `e2-standard-4`), `--disk-gb` (default 50, minimum 50), `--seats`, `--budget`. It prints the firm id, state prefix and job id, and refuses a taken address or an existing firm.

## 14. Monitoring a deployment

**[central VM]** Worker log, the most informative place:

```bash
sudo docker logs -f ns-console-terraform-worker
```

**[local]** The VM appearing:

```powershell
gcloud compute instances list --project=main-i59jif --zone=asia-south1-a `
  --filter="name~^ns-" --format="table(name,status,machineType.basename(),networkInterfaces[0].accessConfigs[0].natIP)"
```

Expected: `ns-<slug>`, `RUNNING`, the machine type you chose, and a public IP.

**[local]** The startup log, through IAP only (the firewall allows no public SSH):

```powershell
gcloud compute ssh ns-<slug> --project=main-i59jif --zone=asia-south1-a --tunnel-through-iap `
  --command="sudo tail -n 150 /var/log/nyayasetu-startup.log"
```

Watch for `NYAYASETU_DEPLOYMENT_FINISHED`, then a block with `firm_slug`, `version`, `public_ip`, `domain`, `url` and `voice=healthy`.

**[firm VM]** Container state and the local CLI:

```bash
cd /opt/nyayasetu/src/deploy/nyayasetu
sudo ./ns status
sudo docker ps --format "table({{.Names}},{{.Status}})"
```

Expected: five firm containers running (`ns-<slug>-pb`, `-engine`, `-gotenberg`, `-voice`, `-app`) plus `councilgpt-traefik-1`, and the database healthy.

**[firm VM]** The provisioning decision record:

```bash
sudo cat /opt/nyayasetu/deployment-result.txt
sudo ls -l /opt/nyayasetu/.gcp-adc
```

Expected: `voice=healthy`, and the marker file present with mode `600`.

## 15. Verifying the app, the voice gateway and ADC

Do all four checks. The first two are what the worker gates on; the third and fourth prove why they pass.

**App:**

**[local]**

```powershell
Invoke-RestMethod "https://<slug>.<ip-dashes>.sslip.io/api/version"
```

Expected: a JSON object with a version. A TLS error means the certificate is not ready yet; wait a minute and retry.

**Voice and credentials:**

**[local]**

```powershell
Invoke-RestMethod "https://<slug>.<ip-dashes>.sslip.io/voice/healthz" |
  Select-Object ok, ready, credentials, model, location
```

Expected: `ok True`, `ready True`, `credentials ok`. `ready False` with `credentials missing` means the gateway is up but ADC failed: go to the role check below. Traefik forwards `/voice/...` without stripping the prefix, which is why the public path is `/voice/healthz`; `/healthz` also answers, for container-local probes.

**ADC on the VM:**

**[firm VM]**

```bash
curl -fsS -H 'Metadata-Flavor: Google' \
  http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token |
  jq '{expires_in, token_type}'
```

Expected: `{"expires_in": 3599, "token_type": "Bearer"}`. This prints no token. A 403 or an empty answer means the VM has no attached identity, which is a Terraform problem, not a Compose one.

**No key file, and the overlay in force:**

**[firm VM]**

```bash
sudo docker inspect ns-<slug>-voice --format '{{json .Config.Env}}' | jq -r '.[] | select(startswith("GOOGLE_APPLICATION_CREDENTIALS"))'
sudo docker inspect ns-<slug>-voice --format '{{json .Mounts}}' | jq -r '.[] | "\(.Source) -> \(.Destination)"' | grep gcp.json
sudo test -e /opt/nyayasetu/secrets/gcp.json && echo "KEY FILE PRESENT (wrong)" || echo "no key file (correct)"
```

Expected: `GOOGLE_APPLICATION_CREDENTIALS=`, `/dev/null -> /secrets/gcp.json`, and `no key file (correct)`. Repeat the two `docker inspect` lines for `ns-<slug>-engine` and `ns-<slug>-app`.

**The Vertex AI grant:**

**[local]**

```powershell
gcloud projects get-iam-policy main-i59jif --flatten="bindings[].members" `
  --filter="bindings.members:ns-<slug-without-dashes>-vm@main-i59jif.iam.gserviceaccount.com" `
  --format="table(bindings.role)"
```

Expected: `roles/aiplatform.user`. The secret-level binding is on the secret, not the project; check it separately:

**[local]**

```powershell
gcloud secrets get-iam-policy <slug>-base-env --project=main-i59jif --format="table(bindings.role,bindings.members)"
```

Expected: `roles/secretmanager.secretAccessor` for `ns-<slug-without-dashes>-vm@main-i59jif.iam.gserviceaccount.com` and nothing else. A missing `roles/aiplatform.user` explains `voice_credentials_unavailable`: IAM changes can take a couple of minutes, and a retry after that succeeds.

Finally, make one real voice call from the firm's app. The health endpoint proves a token; a call proves Vertex accepts it and the model name is available in that location.

## 16. Troubleshooting

| Symptom / `last_error` | Cause | Fix |
|---|---|---|
| `voice_credentials_unavailable` | the voice container answers but ADC returns no token: missing `roles/aiplatform.user`, Vertex API disabled, or IAM not yet propagated | check section 15's two probes; grant the role; wait two minutes; retry |
| `voice_health_timeout` | `/voice/healthz` never answered 200 with `credentials: ok`: container down, route missing, certificate not ready | `sudo docker logs ns-<slug>-voice`, then `docker ps`, then the Traefik logs |
| `application_health_timeout` | app never answered `/api/version` within 30 minutes | read `/var/log/nyayasetu-startup.log`: usually a failed `git clone` (bad `TYPE3_GIT_REF`), a full disk, or a failed image build |
| `terraform_operation_failed`, stderr shows `resourcemanager.projects.setIamPolicy` | the deployment identity cannot make the Vertex binding | managed: section 3's role update; customer: re-run `deploy/nyayasetu/customer-gcp/setup-customer-project.sh` |
| `terraform_operation_failed`, stderr shows `SERVICE_DISABLED` for `aiplatform.googleapis.com` | API off and the identity cannot enable it | `gcloud services enable aiplatform.googleapis.com` and retry |
| `secret_version_missing` | the firm secret has no enabled version and the source is empty or unreadable | add a source version (section 8) and retry |
| `lease_lost` | another attempt or worker took the lease, or the worker restarted | nothing to do; the new attempt continues |
| `impersonation_denied` (customer-owned) | the customer removed the token-creator grant | ask them to restore it |
| voice logs show `Could not load the default credentials` | the overlay was not applied: no marker, or an old checkout without `firm.type3.compose.yml` | check `/opt/nyayasetu/.gcp-adc`, then re-create the containers (section 17) |
| `/secrets/gcp.json` is a directory | an earlier attempt let Docker create it at the absent host path | the startup script removes it when empty; otherwise `sudo rmdir /opt/nyayasetu/secrets/gcp.json` and recreate the containers |
| bootstrap stops with "already exists with different permissions" | custom-role drift, by design | apply the documented `gcloud iam roles update`, then re-run the bootstrap |
| `boot_disk_gb` rejected | below the 50 GB minimum | use 50 or more |
| VM boots but `git clone` fails | `TYPE3_GIT_REF` or `git_repo` names a missing ref | fix the env or the Terraform variable and redeploy |

One habit: never "fix" a Type 3 auth problem by copying a `gcp.json` onto the VM. It defeats the isolation the VM identity provides, and the overlay will ignore it anyway.

## 17. Updating `base.env`, and existing firms

**New firms** read the source secret's `latest` at deployment time. Adding a source version (section 8) is enough; nothing else to do.

**One existing firm:** the source secret is not re-read for firms that already have an enabled version, so update that firm's own secret and recreate its containers.

**[local]** Add a version to the firm's secret:

```powershell
gcloud secrets versions add <slug>-base-env --project=main-i59jif --data-file=.\base.env.type3
```

**[firm VM]** Recreate the containers with the new values. The two project variables must be passed explicitly: without them Compose would take `GCP_PROJECT` from `base.env`, which is the central site's value, not this VM's project.

```bash
cd /opt/nyayasetu/src
sudo env GCP_PROJECT="$(curl -fsS -H 'Metadata-Flavor: Google' \
  http://metadata.google.internal/computeMetadata/v1/project/project-id)" \
  GEMINI_PROJECT="$(curl -fsS -H 'Metadata-Flavor: Google' \
  http://metadata.google.internal/computeMetadata/v1/project/project-id)" \
  docker compose -p ns-<slug> \
    -f deploy/nyayasetu/firm.compose.yml \
    -f deploy/nyayasetu/firm.type3.compose.yml \
    --env-file /opt/nyayasetu/base.env \
    --env-file /opt/nyayasetu/firms/<slug>/.env \
    up -d
```

Expected: the affected containers are recreated; `ns status` stays healthy. Do not use `./ns provision <slug>` for this: it regenerates the firm's local secrets and would log everyone out.

**Firms deployed before this release** have no `roles/aiplatform.user` grant and no ADC marker in their checkout. Fix both:

**[local]** The role, once per existing firm:

```powershell
gcloud projects add-iam-policy-binding main-i59jif `
  --member="serviceAccount:ns-<slug-without-dashes>-vm@main-i59jif.iam.gserviceaccount.com" `
  --role="roles/aiplatform.user" `
  --condition=None
```

**[firm VM]** The marker and the new checkout, then recreate:

```bash
sudo git -C /opt/nyayasetu/src fetch --depth 1 origin <release tag or dev>
sudo git -C /opt/nyayasetu/src checkout -f FETCH_HEAD
printf 'adc\n' | sudo tee /opt/nyayasetu/.gcp-adc >/dev/null
sudo chmod 600 /opt/nyayasetu/.gcp-adc
```

Then run the recreate command above and check `/voice/healthz`.

**A reboot** of a firm VM re-runs the startup script, which re-provisions the firm and regenerates its local secrets (PocketBase admin, engine, voice, platform and connector keys). Prefer the recreate command over rebooting, and treat a reboot as a maintenance action you schedule.

## 18. Safe retries

A failed job can be retried from the firm's page (**Try again**) or by queueing a new job; the attempt counter is recorded in `ns_jobs`.

What makes a retry safe:

- Phase 1 targets only Secret Manager IAM bindings, so a retry cannot destroy a VM an earlier attempt created.
- The per-firm secret is only written when it has no enabled version, so a retry never overwrites a secret someone corrected by hand.
- The GCS lock (`worker.lock.json`, `TYPE3_LEASE_MS` = 120 s) means two workers cannot run the same firm at once. A dead worker's lease expires and the next attempt continues.
- `TYPE3_MAX_ATTEMPTS` defaults to 3 (maximum 10). Exhausting it leaves the job `failed` with the last error code.

What is not safe:

- running a second worker against the same state bucket without changing `TYPE3_WORKER_ID`, or with a different bucket;
- retrying with a `TYPE3_GIT_REF` that does not exist, which just wastes a 20-45 minute boot;
- editing the VM by hand and then retrying, which Terraform will not reconcile into success.

Before a retry, read the failure code in section 12 and fix the cause. Most Type 3 failures are one of: an IAM grant not yet propagated, a missing API, or a bad git ref.

## 19. Safe destroy

Preferred: the firm's page in the console, **Remove the VM**. It queues one `type3_destroy` job after confirmation, and the page follows it.

From a terminal, the same job:

**[worker]**

```bash
node type3-firm.mjs --destroy <firm id>
```

What the destroy removes, and only this: the VM, its boot disk, both firewall rules, the VM service account, the `<slug>-base-env` secret with its versions, the secret accessor and Vertex AI bindings for that service account, and the firm's state objects under its prefix. Shared resources are untouched: the state bucket, the six custom roles, the worker service account, the source secret, and every other firm.

If Terraform created the state objects but the destroy job did not finish, remove the prefix by hand after confirming the VM is gone:

**[local]**

```powershell
gcloud compute instances describe ns-<slug> --zone=asia-south1-a --project=main-i59jif
gcloud storage rm --recursive gs://main-i59jif-nyayasetu-type3-state/nyayasetu/type3/<firm id>/
```

Then mark the firm record `deployment_status = destroyed`, or delete the firm and its jobs from the console.

Do **not** delete the state bucket, the custom roles, the worker service account, or the source secret while another Type 3 firm exists. For a customer-owned firm, the customer can delete their six custom roles after the destroy; leave the APIs alone.

## 20. Costs

For a managed firm with the console defaults (`e2-standard-4`, 50 GB), roughly:

- VM, `asia-south1`: about 0.19 USD an hour, about 4.50 USD a day while running
- 50 GB `pd-balanced` boot disk: about 5 USD a month
- Vertex AI usage: billed by Google per token and per audio minute for voice, transcription and every Gemini call the firm makes. Read the current Vertex AI pricing for the models in `ALLOWED_MODELS` and `VOICE_LIVE_MODEL`; a busy firm's model bill will exceed the VM bill.
- Secret Manager, Cloud Storage, and egress: negligible at firm volume
- A stopped VM still pays for the disk. A destroyed VM pays only for its state objects and the bucket.

The AI spend is per firm and per model. The license's `monthly_ai_budget_inr` is recorded on the firm, not enforced by Google.

## 21. Final checklist

1. `gcloud config get-value project` prints `main-i59jif`. [local]
2. `bootstrap-type3.ps1 -PreflightOnly` is all `[PASS]`. [local]
3. The bootstrap completed, and `nsType3WorkerServices` carries the two project-IAM permissions. [local]
4. `ns-type3-source-base-env` has an `ENABLED` version. [local]
5. `/opt/nyayasetu/console/type3-worker.env` exists, mode 600, with all required values. [central VM]
6. The worker container is `healthy` and logs `type3_worker_listening`. [central VM]
7. The console has `TYPE3_WORKER_URL` and the same `TYPE3_WORKER_KEY`. [central VM]
8. A firm exists with a `type3_apply` job and, for customer-owned, `customer_access_status = verified`. [console]
9. The VM is `RUNNING` under its own name and its own service account. [local]
10. `/opt/nyayasetu/.gcp-adc` exists, and no `/opt/nyayasetu/secrets/gcp.json` does. [firm VM]
11. The three Google services show `GOOGLE_APPLICATION_CREDENTIALS=` and `/dev/null -> /secrets/gcp.json`. [firm VM]
12. The VM service account has `roles/aiplatform.user`. [local]
13. The metadata server returns a token (fields only, never paste the token). [firm VM]
14. `https://<slug>.<ip-dashes>.sslip.io/api/version` answers 200. [local]
15. `https://<slug>.<ip-dashes>.sslip.io/voice/healthz` shows `ready: true`, `credentials: ok`. [local]
16. A real voice call works from the firm's app. [app]
17. The job is `complete` with a URL, and `deployment-result.txt` says `voice=healthy`. [console and firm VM]
