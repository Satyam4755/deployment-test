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

print(f"Digest-only workflow validation tests passed ({3} valid, {len(invalid_cases)} rejected cases).")
PY
