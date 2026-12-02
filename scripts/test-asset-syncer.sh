#!/usr/bin/env bash
# Validate asset-syncer and dependent service ordering in
# roles/erp/templates/compose.yaml.j2 across build, manifest, symlink, sync,
# failure, and idempotency scenarios.

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
compose_tpl="${repo_root}/roles/erp/templates/compose.yaml.j2"

PYTHON_BIN="python3"
if [[ -x "${repo_root}/.venv/bin/python3" ]]; then
  PYTHON_BIN="${repo_root}/.venv/bin/python3"
fi

"$PYTHON_BIN" - "$compose_tpl" <<'PY'
import json
import os
import re
import subprocess
import sys
import tempfile
import yaml

tpl_path = sys.argv[1]
with open(tpl_path, "r", encoding="utf-8") as fh:
    raw = fh.read()

# Verify startup ordering: all dependent Frappe services must wait for
# asset-syncer with condition: service_completed_successfully.
cleaned_for_yaml = re.sub(r"\{%.*?%\}", "", raw, flags=re.DOTALL)
cleaned_for_yaml = re.sub(r"\{\{.*?\}\}", "placeholder", cleaned_for_yaml)
full_doc = yaml.safe_load(cleaned_for_yaml)
services = full_doc["services"]
for svc in (
    "configurator",
    "backend",
    "websocket",
    "frappe-frontend",
    "queue-short",
    "queue-long",
    "scheduler",
):
    dep = services[svc].get("depends_on", {}).get("asset-syncer", {})
    assert dep.get("condition") == "service_completed_successfully", (
        f"Service {svc} must depend on asset-syncer: service_completed_successfully"
    )

# Extract raw asset-syncer shell script
rendered = (
    raw.replace("{{ erp_image }}", "ghcr.io/knapsfs/dhanada@sha256:" + "a" * 64)
    .replace("{{ erp_image_digest | string | trim }}", "sha256:" + "a" * 64)
)
asset_syncer_yaml = rendered.split("\n  configurator:", 1)[0]
doc = yaml.safe_load(asset_syncer_yaml)
script = doc["services"]["asset-syncer"]["command"][2].replace("$$", "$")


def run_case(mode: str):
    with tempfile.TemporaryDirectory() as tmp:
        bench_dir = os.path.join(tmp, "frappe-bench")
        apps_dir = os.path.join(bench_dir, "apps")
        sites_dir = os.path.join(bench_dir, "sites")
        assets_dir = os.path.join(sites_dir, "assets")
        vol_dir = os.path.join(tmp, "assets_vol")
        bin_dir = os.path.join(tmp, "bin")
        build_log = os.path.join(tmp, "bench_builds.log")

        os.makedirs(os.path.join(apps_dir, "frappe", "frappe", "public", "dist", "js"))
        os.makedirs(os.path.join(apps_dir, "blog", "blog", "public", "dist", "css"))
        # App without a public directory (must not crash ensure_asset_symlinks)
        os.makedirs(os.path.join(apps_dir, "helper_no_public", "helper_no_public"))
        os.makedirs(assets_dir)
        os.makedirs(vol_dir)
        os.makedirs(bin_dir)

        os.symlink("../../apps/frappe/frappe/public", os.path.join(assets_dir, "frappe"))

        css_filename = "blog.bundle.NEWHASH9.css"

        if mode == "stale_dir":
            os.makedirs(os.path.join(assets_dir, "blog", "dist", "css"))
        elif mode == "broken_symlink":
            os.symlink("/nonexistent/blog/public", os.path.join(assets_dir, "blog"))
        elif mode == "stale_manifest":
            # Pre-existing stale assets.json referencing an old hash that does not exist
            with open(os.path.join(assets_dir, "assets.json"), "w", encoding="utf-8") as fh:
                json.dump(
                    {"blog.bundle.css": "/assets/blog/dist/css/blog.bundle.OLDSTALE.css"},
                    fh,
                )

        # Stub `bench build --production`
        bench_stub = os.path.join(bin_dir, "bench")
        with open(bench_stub, "w", encoding="utf-8") as fh:
            fh.write("#!/usr/bin/env bash\nset -euo pipefail\n")
            fh.write(f'echo "BUILD" >> "{build_log}"\n')
            if mode == "build_failure":
                fh.write('echo "Simulated esbuild failure" >&2\nexit 2\n')
            else:
                fh.write(
                    f'mkdir -p "{apps_dir}/frappe/frappe/public/dist/js"\n'
                    f'mkdir -p "{apps_dir}/blog/blog/public/dist/css"\n'
                    f'echo "console.log(1);" > "{apps_dir}/frappe/frappe/public/dist/js/frappe.bundle.ABC12345.js"\n'
                )
                if mode != "genuinely_missing":
                    fh.write(
                        f'echo "body{{}}" > "{apps_dir}/blog/blog/public/dist/css/{css_filename}"\n'
                    )
                # Simulate Frappe esbuild behavior: merge with existing assets.json if present!
                fh.write(
                    f"""python3 - <<'JSONPY'
import json, os
p = "{assets_dir}/assets.json"
data = json.load(open(p)) if os.path.isfile(p) else {{}}
data.update({{
  "frappe.bundle.js": "/assets/frappe/dist/js/frappe.bundle.ABC12345.js",
  "blog.bundle.css": "/assets/blog/dist/css/{css_filename}"
}})
json.dump(data, open(p, "w"))
JSONPY
"""
                )
        os.chmod(bench_stub, 0o755)

        patched_script = script.replace("/home/frappe/frappe-bench", bench_dir).replace(
            "/mnt/assets_vol", vol_dir
        )
        env = os.environ.copy()
        env["PATH"] = bin_dir + ":" + env["PATH"]

        proc = subprocess.run(
            ["bash", "-c", patched_script],
            env=env,
            capture_output=True,
            text=True,
        )

        if mode in ("genuinely_missing", "build_failure"):
            assert proc.returncode != 0, f"{mode}: expected non-zero exit"
            assert not os.path.isfile(
                os.path.join(vol_dir, ".built-for-sha256:" + "a" * 64)
            ), f"{mode}: marker must not be written on failure"
            if mode == "genuinely_missing":
                assert css_filename in proc.stdout + proc.stderr
            return

        assert proc.returncode == 0, (
            f"{mode}: expected rc=0, got {proc.returncode}:\n{proc.stdout}\n{proc.stderr}"
        )
        synced_css = os.path.join(vol_dir, "blog", "dist", "css", css_filename)
        assert os.path.isfile(synced_css) and not os.path.islink(synced_css), (
            f"{mode}: {css_filename} must exist as a real file in synced volume"
        )
        manifest_data = json.load(open(os.path.join(vol_dir, "assets.json"), encoding="utf-8"))
        assert manifest_data["blog.bundle.css"] == f"/assets/blog/dist/css/{css_filename}"
        assert "OLDSTALE" not in json.dumps(manifest_data)
        marker = os.path.join(vol_dir, ".built-for-sha256:" + "a" * 64)
        assert os.path.isfile(marker), f"{mode}: build marker missing"

        if mode == "idempotent":
            proc2 = subprocess.run(
                ["bash", "-c", patched_script],
                env=env,
                capture_output=True,
                text=True,
            )
            assert proc2.returncode == 0, f"idempotent 2nd run failed: {proc2.stdout}\n{proc2.stderr}"
            assert "skipping bench build" in proc2.stdout
            builds = open(build_log, encoding="utf-8").read().splitlines()
            assert len(builds) == 1, f"Expected 1 build across 2 runs, got {len(builds)}"


for ok_mode in (
    "missing_symlink",
    "stale_dir",
    "broken_symlink",
    "stale_manifest",
    "idempotent",
):
    run_case(ok_mode)

for fail_mode in ("genuinely_missing", "build_failure"):
    run_case(fail_mode)

# Verify configurator & backend override image entrypoint so the image's
# default entrypoint cannot attempt `rm -rf /home/frappe/frappe-bench/sites/assets`
# on the mounted assets-vol.
assert services["configurator"].get("entrypoint") == [], (
    "configurator must set entrypoint: [] to avoid removing mounted sites/assets"
)
assert services["backend"].get("entrypoint") == [], (
    "backend must set entrypoint: [] to avoid removing mounted sites/assets"
)

# Test configurator command directly against a mounted/protected sites/assets dir
cfg_raw = full_doc["services"]["configurator"]["command"][2].replace("$$", "$")


def run_configurator_case(with_assets: bool):
    with tempfile.TemporaryDirectory() as tmp:
        bench_dir = os.path.join(tmp, "frappe-bench")
        sites_dir = os.path.join(bench_dir, "sites")
        assets_dir = os.path.join(sites_dir, "assets")
        bin_dir = os.path.join(tmp, "bin")
        docker_scripts = os.path.join(tmp, "docker_scripts")
        os.makedirs(os.path.join(assets_dir, "blog", "dist", "css"))
        os.makedirs(bin_dir)
        os.makedirs(docker_scripts)

        css_file = os.path.join(assets_dir, "blog", "dist", "css", "blog.bundle.NEWHASH9.css")
        if with_assets:
            with open(os.path.join(assets_dir, "assets.json"), "w", encoding="utf-8") as fh:
                json.dump({"blog.bundle.css": "/assets/blog/dist/css/blog.bundle.NEWHASH9.css"}, fh)
            with open(css_file, "w", encoding="utf-8") as fh:
                fh.write("body{}")

        bench_stub = os.path.join(bin_dir, "bench")
        with open(bench_stub, "w", encoding="utf-8") as fh:
            fh.write("#!/usr/bin/env bash\nexit 0\n")
        os.chmod(bench_stub, 0o755)

        cfg_stub = os.path.join(docker_scripts, "configure-site.sh")
        with open(cfg_stub, "w", encoding="utf-8") as fh:
            fh.write("#!/usr/bin/env bash\nexit 0\n")
        os.chmod(cfg_stub, 0o755)

        patched_cfg = (
            cfg_raw.replace("/home/frappe/frappe-bench", bench_dir)
            .replace("/docker/scripts/configure-site.sh", cfg_stub)
        )
        env = os.environ.copy()
        env["PATH"] = bin_dir + ":" + env["PATH"]
        env.update(
            {
                "DB_HOST": "mariadb",
                "DB_PORT": "3306",
                "REDIS_CACHE": "redis-cache:6379",
                "REDIS_QUEUE": "redis-queue:6379",
                "REDIS_SOCKETIO": "redis-queue:6379",
                "SOCKETIO_PORT": "9000",
            }
        )

        inode_before = os.stat(assets_dir).st_ino
        proc = subprocess.run(["bash", "-c", patched_cfg], env=env, capture_output=True, text=True)
        if not with_assets:
            assert proc.returncode != 0, "configurator must fail when assets.json is missing"
            return

        assert proc.returncode == 0, f"configurator failed: {proc.stdout}\n{proc.stderr}"
        assert os.stat(assets_dir).st_ino == inode_before, "sites/assets mount point was replaced"
        assert os.path.isfile(css_file), "existing valid assets in sites/assets were deleted"

        # Repeated run must remain idempotent
        proc2 = subprocess.run(["bash", "-c", patched_cfg], env=env, capture_output=True, text=True)
        assert proc2.returncode == 0, f"configurator repeat run failed: {proc2.stdout}\n{proc2.stderr}"
        assert os.stat(assets_dir).st_ino == inode_before
        assert os.path.isfile(css_file)


run_configurator_case(with_assets=True)
run_configurator_case(with_assets=False)

print(
    "asset-syncer tests passed (5 success/idempotency cases + 2 fail-closed cases + startup ordering + configurator mount preservation)."
)
PY