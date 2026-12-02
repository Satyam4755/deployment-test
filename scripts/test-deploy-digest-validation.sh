#!/usr/bin/env bash
# Validate that .github/workflows/deploy-app.yml accepts only immutable
# sha256:<64 lowercase hex> digests and rejects tags, commit SHAs, and
# malformed digests.

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
workflow_file="${repo_root}/.github/workflows/deploy-app.yml"

PYTHON_BIN="python3"
if [[ -x "${repo_root}/.venv/bin/python3" ]]; then
  PYTHON_BIN="${repo_root}/.venv/bin/python3"
fi

"$PYTHON_BIN" - "$workflow_file" <<'PY'
import os
import subprocess
import sys
import tempfile
import yaml

workflow_path = sys.argv[1]
with open(workflow_path, "r", encoding="utf-8") as fh:
    wf = yaml.safe_load(fh)

on_cfg = wf.get("on") or wf.get(True)
wd_inputs = on_cfg["workflow_dispatch"]["inputs"]
assert "version" not in wd_inputs, "workflow_dispatch must not accept 'version'"
assert "digest" in wd_inputs and wd_inputs["digest"]["required"] is True, (
    "workflow_dispatch.inputs.digest must exist and be required: true"
)

validate_step = next(
    s for s in wf["jobs"]["prepare"]["steps"] if s.get("id") == "validate"
)
script = validate_step["run"].replace("${{ github.event_name }}", "test")

def run_validate(event_name, digest, environment="development"):
    with tempfile.TemporaryDirectory() as tmp:
        out_file = os.path.join(tmp, "github_output")
        sum_file = os.path.join(tmp, "step_summary")
        open(out_file, "w").close()
        open(sum_file, "w").close()

        env = os.environ.copy()
        env.update(
            {
                "GITHUB_OUTPUT": out_file,
                "GITHUB_STEP_SUMMARY": sum_file,
                "EVENT_NAME": event_name,
                "PAYLOAD_DIGEST": digest if event_name == "repository_dispatch" else "",
                "PAYLOAD_ENVIRONMENT": environment if event_name == "repository_dispatch" else "",
                "PAYLOAD_ACTOR": "tester" if event_name == "repository_dispatch" else "",
                "INPUT_DIGEST": digest if event_name == "workflow_dispatch" else "",
                "INPUT_ENVIRONMENT": environment if event_name == "workflow_dispatch" else "",
                "DEFAULT_ACTOR": "tester",
            }
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            env=env,
            capture_output=True,
            text=True,
        )
        outputs = open(out_file).read() if proc.returncode == 0 else ""
        return proc.returncode, proc.stdout + proc.stderr, outputs

valid_digest = "sha256:" + "0123456789abcdef" * 4

# Valid digests must succeed and pass unchanged
for ev, env_name in [
    ("workflow_dispatch", "development"),
    ("workflow_dispatch", "production"),
    ("repository_dispatch", "development"),
]:
    rc, log, out = run_validate(ev, valid_digest, env_name)
    assert rc == 0, f"Expected valid digest to pass for {ev}/{env_name}, got rc={rc}: {log}"
    assert f"digest={valid_digest}\n" in out, f"Digest output altered or missing: {out}"

# Tags, commit SHAs, uppercase, and malformed digests must be rejected
invalid_cases = [
    ("workflow_dispatch", "1.16.14", "development"),
    ("workflow_dispatch", "v1.16.14", "development"),
    ("workflow_dispatch", "latest", "development"),
    ("workflow_dispatch", "develop", "development"),
    ("workflow_dispatch", "sha-1a2b3c4", "development"),
    ("workflow_dispatch", "1a2b3c4d5e6f", "development"),
    ("workflow_dispatch", "0123456789abcdef" * 4, "development"),
    ("workflow_dispatch", "SHA256:" + "0123456789abcdef" * 4, "development"),
    ("workflow_dispatch", "sha256:" + "0123456789ABCDEF" * 4, "development"),
    ("workflow_dispatch", "sha256:" + "a" * 63, "development"),
    ("workflow_dispatch", "sha256:" + "a" * 65, "development"),
    ("workflow_dispatch", "sha256:" + "g" * 64, "development"),
    ("workflow_dispatch", "", "development"),
    ("repository_dispatch", "1.16.14", "development"),
    ("repository_dispatch", valid_digest, "production"),
]

for ev, bad_ref, env_name in invalid_cases:
    rc, log, _ = run_validate(ev, bad_ref, env_name)
    assert rc != 0, f"Expected rejection for {ev} ref={bad_ref!r} env={env_name}, but rc=0"

# Verify deploy-app.yml checks host erp-deploy schema before executing it
for job_name in ("deploy-development", "deploy-production"):
    steps = wf["jobs"][job_name]["steps"]
    step_names = [s.get("name", "") for s in steps]
    verify_idx = next(
        i for i, n in enumerate(step_names) if "Verify host erp-deploy" in n
    )
    deploy_idx = next(
        i for i, n in enumerate(step_names) if n == "Deploy application image"
    )
    assert verify_idx < deploy_idx, (
        f"{job_name}: host erp-deploy verification must run before deployment"
    )
    assert "erp-deploy-schema: digest-only-v1" in steps[verify_idx]["run"], (
        f"{job_name}: verification step must check digest-only-v1 schema"
    )

print(f"Digest-only workflow validation tests passed ({3} valid, {len(invalid_cases)} rejected cases).")
PY

# Verify roles/erp/templates/erp-deploy.j2 accepts sha256 digests directly,
# constructs <repo>@sha256:<digest>, and rejects semantic versions/invalid refs.
erp_deploy_tpl="${repo_root}/roles/erp/templates/erp-deploy.j2"
grep -q '^# erp-deploy-schema: digest-only-v1$' "$erp_deploy_tpl"

"$PYTHON_BIN" - "$erp_deploy_tpl" <<'PY'
import os
import stat
import subprocess
import sys
import tempfile

tpl_path = sys.argv[1]
with open(tpl_path, "r", encoding="utf-8") as fh:
    script_text = fh.read().replace("{{ erp_image_repository }}", "ghcr.io/knapsfs/dhanada")

with tempfile.TemporaryDirectory() as tmp:
    bin_dir = os.path.join(tmp, "bin")
    app_dir = os.path.join(tmp, "app")
    os.makedirs(bin_dir)
    os.makedirs(app_dir)

    script_path = os.path.join(tmp, "erp-deploy")
    conf_path = os.path.join(tmp, "deploy.conf")
    log_path = os.path.join(tmp, "erp-deploys.log")
    compose_path = os.path.join(app_dir, "compose.yaml")

    # Patch host paths to temp paths and disable chown for unprivileged test run
    patched = (
        script_text
        .replace('CONFIG_FILE="/etc/erp/deploy.conf"', f'CONFIG_FILE="{conf_path}"')
        .replace('DEPLOY_LOG="/var/log/erp-deploys.log"', f'DEPLOY_LOG="{log_path}"')
        .replace('chown root:root "$DEPLOY_LOG"', 'true')
    )
    if sys.platform == "darwin":
        # macOS BSD sed requires an explicit empty extension after -i and Bash 3.2
        # keeps double backslashes in ${var//./\\.}.
        patched = patched.replace('sed -i -E', "sed -i '' -E").replace(
            'REPO_ESC="${IMAGE_REPO//./\\\\.}"', 'REPO_ESC="${IMAGE_REPO//./\\.}"'
        )
    with open(script_path, "w", encoding="utf-8") as fh:
        fh.write(patched)
    os.chmod(script_path, 0o755)

    with open(conf_path, "w", encoding="utf-8") as fh:
        fh.write(
            f'APP_DIR="{app_dir}"\n'
            f'COMPOSE_FILE="{compose_path}"\n'
            'SITE_NAME="test.example.com"\n'
            'DOMAIN="test.example.com"\n'
            'ENVIRONMENT="development"\n'
        )

    for stub_name in ("docker", "curl"):
        stub_path = os.path.join(bin_dir, stub_name)
        with open(stub_path, "w", encoding="utf-8") as fh:
            fh.write("#!/usr/bin/env bash\nexit 0\n")
        os.chmod(stub_path, 0o755)

    valid_digest = "sha256:" + "0123456789abcdef" * 4
    compose_initial = (
        'services:\n'
        '  asset-syncer:\n'
        '    image: "ghcr.io/knapsfs/dhanada:1.16.14"\n'
        '    command:\n'
        '      - |\n'
        '        VERSION="1.16.14"\n'
        '  backend:\n'
        '    image: "ghcr.io/knapsfs/dhanada:1.16.14"\n'
    )
    with open(compose_path, "w", encoding="utf-8") as fh:
        fh.write(compose_initial)

    env = os.environ.copy()
    env["PATH"] = bin_dir + ":" + env["PATH"]
    env["DEPLOY_ACTOR"] = "tester"
    env["DEPLOY_RUN_URL"] = "https://example.invalid/runs/1"

    ok = subprocess.run([script_path, valid_digest], env=env, capture_output=True, text=True)
    assert ok.returncode == 0, f"erp-deploy rejected valid digest: {ok.stdout}\n{ok.stderr}"
    updated_compose = open(compose_path, "r", encoding="utf-8").read()
    expected_ref = f"ghcr.io/knapsfs/dhanada@{valid_digest}"
    assert updated_compose.count(f'image: "{expected_ref}"') == 2, updated_compose
    assert f'VERSION="{valid_digest}"' in updated_compose, updated_compose

    for bad_input in ("1.16.14", "v1.16.14", "latest", "sha256:abc", "SHA256:" + "a" * 64):
        bad = subprocess.run([script_path, bad_input], env=env, capture_output=True, text=True)
        assert bad.returncode != 0, f"erp-deploy unexpectedly accepted {bad_input!r}"

print("erp-deploy template digest-only tests passed (1 valid, 5 rejected cases).")
PY

# Verify Ansible group_vars, defaults, and compose.yaml.j2 enforce digest-only
# references (<repo>@sha256:<digest>) with no erp_image_version or 1.16.14 fallback.
"$PYTHON_BIN" - "$repo_root" <<'PY'
import os
import re
import sys
import yaml
from jinja2 import Environment

root = sys.argv[1]
all_vars = yaml.safe_load(open(os.path.join(root, "group_vars/all/main.yml"), encoding="utf-8"))
dev_vars = yaml.safe_load(open(os.path.join(root, "group_vars/development/main.yml"), encoding="utf-8"))
prod_vars = yaml.safe_load(open(os.path.join(root, "group_vars/production/main.yml"), encoding="utf-8"))
erp_defaults = yaml.safe_load(open(os.path.join(root, "roles/erp/defaults/main.yml"), encoding="utf-8"))

for name, cfg in (("group_vars/all", all_vars), ("roles/erp/defaults", erp_defaults)):
    assert "erp_image_version" not in cfg, f"{name} must not define erp_image_version"
    assert "erp_image_ref" not in cfg, f"{name} must not define erp_image_ref"
    assert "@" in cfg["erp_image"] and ":" not in cfg["erp_image"].split("@")[0], (
        f"{name}.erp_image must use '@' digest separator only: {cfg['erp_image']}"
    )

assert "erp_image_digest" in dev_vars, "group_vars/development/main.yml must define erp_image_digest"
assert "erp_image_digest" in prod_vars, "group_vars/production/main.yml must define erp_image_digest"

# Render erp_image and compose.yaml.j2 with knapsdocker/dhanada + sha256 digest
digest = "sha256:" + "0123456789abcdef" * 4
env = Environment()
env.filters["ternary"] = lambda val, true_val, false_val: true_val if val else false_val
env.filters["bool"] = bool
erp_image = env.from_string(all_vars["erp_image"]).render(
    erp_image_repository="knapsdocker/dhanada",
    erp_image_digest=digest,
)
assert erp_image == f"knapsdocker/dhanada@{digest}", f"Unexpected erp_image: {erp_image}"

compose_tpl = open(os.path.join(root, "roles/erp/templates/compose.yaml.j2"), encoding="utf-8").read()
rendered_compose = env.from_string(compose_tpl).render(
    erp_image=erp_image,
    erp_image_digest=digest,
    site_name="local.knaps.app",
    domain="local.knaps.app",
    base_dir="/home/deployowner/app_server_dev",
    traefik_cert_resolver="cloudflare",
    traefik_crowdsec_enabled=False,
    traefik_origin_cloudflare_only=False,
    frappe_enable_logger=True,
    frappe_host_name="https://local.knaps.app",
    frappe_email_enabled=False,
    frappe_mail_server="",
    frappe_mail_port=587,
    frappe_mail_login="",
    frappe_mail_use_ssl=False,
    frappe_mail_use_tls=True,
    frappe_auto_email_id="",
    frappe_email_sender_name="Dhanada",
    frappe_site_apps=["erpnext", "dhanada"],
)
compose_doc = yaml.safe_load(rendered_compose)
for svc in (
    "asset-syncer",
    "configurator",
    "backend",
    "websocket",
    "frappe-frontend",
    "queue-short",
    "queue-long",
    "scheduler",
):
    img = compose_doc["services"][svc]["image"]
    assert img == f"knapsdocker/dhanada@{digest}", f"{svc} rendered unexpected image: {img}"
assert "knapsdocker/dhanada:" not in rendered_compose, "compose.yaml.j2 must never render :<tag>"

print("Ansible/Compose digest-only template tests passed.")
PY
