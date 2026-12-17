# Customer-owned GCP: project setup

One script, run once, in the customer's own Google Cloud project.

```sh
./setup-customer-project.sh --project medha-law-prod --region asia-south1 --zone asia-south1-a --dry-run
./setup-customer-project.sh --project medha-law-prod --region asia-south1 --zone asia-south1-a
```

It creates:

- one service account, `ns-deployer@<project>.iam.gserviceaccount.com`, whose
  description records the authorised region and zone (the verifier reads it and
  refuses any other placement);
- six project custom roles: five with IAM conditions, scoped to `ns-*` resources,
  `*-base-env` secrets, the default network, and the authorised zone, plus a
  project-scoped role that can set this project's IAM policy so each firm VM can
  be given `roles/aiplatform.user` (Vertex AI, through Application Default
  Credentials, with no key file);
- role bindings for that service account;
- one impersonation grant: `roles/iam.serviceAccountTokenCreator` for
  `ns-type3-worker@main-i59jif.iam.gserviceaccount.com`, on that account only.

It does **not** create a VM, a secret, a bucket, or a key, and it does not touch
another project. It is idempotent.

Options: `--deployer <id>` (default `ns-deployer`), `--worker <email>`,
`--yes` (no confirmation prompt), `--dry-run`.

The full picture, including the manual equivalent, verification, destroy and
troubleshooting, is in [`docs/TYPE3-CUSTOMER-OWNED-GCP.md`](../../../docs/TYPE3-CUSTOMER-OWNED-GCP.md).
