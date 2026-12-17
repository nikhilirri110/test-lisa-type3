import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import { REQUIRED_PERMISSIONS } from '../deploy/nyayasetu/terraform-worker/gcp-verify.mjs';

// The VM's attached service account is what makes Application Default
// Credentials work on a Type 3 firm VM. It can reach Secret Manager through a
// per-secret binding, but Vertex AI needs a project-level grant:
// roles/aiplatform.user. Without it the containers authenticate and every model
// call is refused, which is the failure this whole change fixes.

const repo = path.resolve(fileURLToPath(new URL('..', import.meta.url)));
const read = (...parts) => readFileSync(path.join(repo, ...parts), 'utf8');

const mainTf = read('deploy', 'nyayasetu', 'terraform', 'main.tf');
const variablesTf = read('deploy', 'nyayasetu', 'terraform', 'variables.tf');
const worker = read('deploy', 'nyayasetu', 'terraform-worker', 'terraform.mjs');
const bootstrap = read('scripts', 'bootstrap-type3.ps1');
const customerSetup = read('deploy', 'nyayasetu', 'customer-gcp', 'setup-customer-project.sh');
const startup = read('deploy', 'nyayasetu', 'terraform', 'scripts', 'startup.sh.tftpl');

describe('VM service account for Vertex AI', () => {
  it('grants roles/aiplatform.user to the firm VM identity', () => {
    expect(mainTf).toMatch(/resource "google_project_iam_member" "firm_vm_aiplatform" \{/);
    expect(mainTf).toMatch(/role\s+= "roles\/aiplatform\.user"/);
    expect(mainTf).toMatch(/member\s+= "serviceAccount:\$\{google_service_account\.firm_vm\.email\}"/);
    expect(mainTf).toMatch(/count\s+= var\.grant_vm_aiplatform_role \? 1 : 0/);
  });

  it('enables the Vertex AI API and waits for it before booting the VM', () => {
    expect(mainTf).toMatch(/resource "google_project_service" "aiplatform" \{/);
    expect(mainTf).toMatch(/service\s+= "aiplatform\.googleapis\.com"/);
    expect(mainTf).toMatch(/disable_on_destroy = false/);
    expect(mainTf).toMatch(/depends_on = \[[\s\S]*google_project_iam_member\.firm_vm_aiplatform[\s\S]*google_project_service\.aiplatform/);
    // The startup script must not race the grant: it only records what it saw.
    expect(startup).toContain('/voice/healthz');
  });

  it('gives the deployment identity only that one role, gated by a variable', () => {
    expect(variablesTf).toMatch(/variable "grant_vm_aiplatform_role" \{[\s\S]*default\s+= true/);
    expect(variablesTf).toMatch(/resourcemanager\.projects\.getIamPolicy/);
    expect(worker).toMatch(/grant_vm_aiplatform_role: true/);
    // The least-privilege claim must stay true: no broader Vertex role.
    expect(mainTf).not.toContain('roles/aiplatform.admin');
    expect(mainTf).not.toContain('roles/editor');
    expect(mainTf).not.toContain('roles/owner');
  });

  it('lets the managed worker make a project IAM binding', () => {
    expect(bootstrap).toMatch(/\$projectRolePermissions = @\([\s\S]*'resourcemanager\.projects\.getIamPolicy'[\s\S]*'resourcemanager\.projects\.setIamPolicy'[\s\S]*\)/);
  });

  it('lets a customer deployment make the same binding, and says so', () => {
    expect(customerSetup).toMatch(/nsCustomerIamBindings\)\n\s+echo 'resourcemanager\.projects\.getIamPolicy,resourcemanager\.projects\.setIamPolicy'/);
    expect(customerSetup).toMatch(/binding nsCustomerIamBindings/);
    // The trust consequence is written next to the grant, not hidden.
    expect(customerSetup).toMatch(/compromised deployment identity/);
    expect(REQUIRED_PERMISSIONS).toContain('resourcemanager.projects.setIamPolicy');
  });

  it('does not need a service-account key on a Type 3 VM', () => {
    expect(startup).not.toMatch(/gcloud iam service-accounts keys create/);
    expect(startup).not.toMatch(/base64 -d.*\.json/);
    expect(startup).toContain('.gcp-adc');
  });
});
