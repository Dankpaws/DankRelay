import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import deploy_probe


ROOT = Path(__file__).resolve().parent


class ScriptCase(unittest.TestCase):
    def run_script(self, *args, cwd=ROOT, env=None, success=True):
        proc = subprocess.run(args, cwd=cwd, env=env, capture_output=True,
                              text=True, timeout=20, stdin=subprocess.DEVNULL)
        self.assertEqual(proc.returncode == 0, success, proc.stderr + proc.stdout)
        return proc


class DeployTest(ScriptCase):
    def test_shell_and_bundle(self):
        for name in ("deploy.sh", "check-deps.sh", "install-desktop.sh", "mac/build.sh"):
            self.run_script("bash", "-n", name)
        self.run_script("sh", "-n", "mac/build.sh")
        build = (ROOT / "mac/build.sh").read_text()
        self.assertIn("Deploy.swift", build)
        self.assertIn("deploy-files.txt", build)
        self.assertIn("Set Up Linux Host…", (ROOT / "mac/Menus.swift").read_text())
        self.assertTrue((ROOT / "mac/Deploy.swift").is_file())
        for file in (ROOT / "deploy-files.txt").read_text().splitlines():
            self.assertTrue((ROOT / file).is_file(), file)

    def test_help_and_invalid_arguments(self):
        help_text = self.run_script("./deploy.sh", "--help").stdout
        for flag in ("--local", "--probe-local", "--de", "--no-quic", "--no-mac", "--json"):
            self.assertIn(flag, help_text)
        for args in ([], ["--local", "host"], ["--local", "--de", "gnome"],
                     ["--local", "--prefix"], ["host", "--prefix", "/usr;id"],
                     ["-oProxyCommand=bad"], ["a@b c"], ["a", "b"]):
            self.run_script("./deploy.sh", "--dry-run", *args, success=False)

    def test_dry_run(self):
        for target in ("--local", "user@example-host"):
            for de in ("plasma", "icewm"):
                plan = self.run_script("./deploy.sh", target, "--yes", "--dry-run",
                                       "--de", de, "--prefix", "/opt/dr").stdout
                self.assertIn("make PREFIX=/opt/dr terminal", plan)
                self.assertIn("check-deps.sh", plan)
                self.assertEqual("install-desktop.sh --plasma" in plan, de == "plasma")
                self.assertIn(("plasma1" if de == "plasma" else "desktop1") + "/quic_lib", plan)
                self.assertEqual("StrictHostKeyChecking=yes" in plan, target != "--local")
                self.assertEqual("mac/build.sh" in plan, target != "--local")
                if target != "--local":
                    self.assertIn("RemoteHost=" + target, plan)
                    self.assertIn("sh mac/build.sh -> ~/Applications/DankRelay.app", plan)
        out = self.run_script("./deploy.sh", "user@example-host", "--dry-run",
                              "--no-quic", "--no-mac").stdout
        self.assertNotIn("aioquic", out)
        self.assertNotIn("mac/build.sh", out)
        plan = json.loads(self.run_script("./deploy.sh", "--local", "--dry-run", "--json").stdout)
        self.assertTrue(plan["dry_run"])
        self.assertFalse(plan["mac"])

    def test_json_probe(self):
        for cmd in (("./deploy.sh", "--probe-local", "--json"),
                    ("./check-deps.sh", "--json", "--de", "icewm")):
            report = json.loads(self.run_script(*cmd).stdout)
            for key in ("gpu", "nvenc", "plasma", "icewm", "pipewire", "aioquic",
                        "libopus", "systemd_user", "linger", "uinput", "installed", "ready"):
                self.assertIsInstance(report[key], bool, key)
            for key in ("version", "path", "render_node", "install_command"):
                self.assertIsInstance(report[key], (str, type(None)))
            self.assertIsInstance(report["distro"], str)
            self.assertIsInstance(report["missing"], list)
            self.assertEqual(report["ready"], not report["missing"])
            self.assertEqual(report["de"], "icewm" if "icewm" in cmd else "plasma")

    def test_package_guidance(self):
        for distro, manager in (("arch", "pacman"), ("fedora", "dnf"),
                                ("debian", "apt"), ("ubuntu", "apt")):
            with patch.object(deploy_probe.platform, "freedesktop_os_release", return_value={"ID": distro}), \
                    patch.object(deploy_probe, "command", return_value=None):
                args = type("Args", (), dict(de="icewm", prefix="/usr", no_quic=True))
                report = deploy_probe.probe(args)
                self.assertIn(manager, report["install_command"])
                self.assertIn("icewm", report["install_command"])
                self.assertIn("zlib", report["install_command"])
                self.assertNotIn("kwin", report["install_command"])
                self.assertNotIn("pip", report["install_command"])
                self.assertFalse(report["systemd_user"])


class DeploymentFixture(ScriptCase):
    """Simulate a fresh remote home with no SSH server, GPU or package downloads."""
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.bin = self.home / "bin"
        self.bin.mkdir()
        self.repo = self.home / "checkout"
        self.repo.mkdir()
        for name in (ROOT / "deploy-files.txt").read_text().splitlines():
            shutil.copy2(ROOT / name, self.repo)
        self.env = dict(os.environ, HOME=str(self.home), ICE_PREFIX=str(self.home),
                        PATH=str(self.bin) + ":" + os.environ["PATH"])
        self.stub("ssh", '''
echo "$@" >> "$HOME/ssh.log"
[ "$4" = StrictHostKeyChecking=yes ] || exit 42
shift 7
[ "$1" != "command -v rsync >/dev/null" ] || exit "${RSYNC_STATUS:-1}"
cd "$HOME"
exec bash -c "$1"''')

    def stub(self, name, code):
        script = self.bin / name
        script.write_text("#!/bin/bash\nset -eu\n" + code + "\n")
        script.chmod(0o755)

    def deploy(self, *args, **kwargs):
        return self.run_script("./deploy.sh", "user@example-host", "--yes", "--no-mac",
                               *args, env=self.env, cwd=self.repo, **kwargs)

    def test_failed_auth_stops_before_sync(self):
        self.stub("ssh", "exit 255")
        result = self.deploy("--json", success=False)
        self.assertEqual(json.loads(result.stdout)["exit_code"], result.returncode)
        self.assertIn("ssh-copy-id", result.stderr)
        self.assertIn("fingerprint", result.stderr)
        self.assertFalse((self.home / ".local").exists())

    def test_remote_probe_and_failed_preflight_do_not_sync(self):
        self.assertIn("gpu", json.loads(self.deploy("--probe", "--json").stdout))
        (self.repo / "deploy_probe.py").write_text("raise SystemExit(1)")
        self.deploy(success=False)
        self.assertFalse((self.home / ".local").exists())

    def prepare_install(self):
        (self.repo / "deploy_probe.py").write_text(
            'import sys\nif "--json" in sys.argv: print(\'{"ready":true}\')\n')
        (self.repo / ".env").write_text("do not sync")
        self.stub("make", 'echo built > terminal; chmod +x terminal')
        for name in ("icewm", "icewm-menu-fdo", "alacritty"):
            self.stub(name, "exit 0")
        for directory in ("share/icewm/icons", "share/icewm/themes", "lib"):
            (self.home / directory).mkdir(parents=True)
        for lib in ("libwlroots-0.20.so", "libseat.so.1", "libliftoff.so.0",
                    "libxcb-errors.so.0", "libImlib2.so.1"):
            (self.home / "lib" / lib).write_text("fixture")
        return self.home / ".local/share/dankrelay"

    def test_tar_install_and_smoke(self):
        base = self.prepare_install()
        (self.repo / "VERSION").write_text("2027.01.05\n")
        for de, folder in (("plasma", "plasma1"), ("icewm", "desktop1")):
            result = self.deploy("--de", de, "--prefix", str(self.home), "--no-quic", "--json")
            self.assertTrue(json.loads(result.stdout)["ready"])
            self.assertIn("Host ready", result.stderr)
            self.assertFalse((base / "src/.env").exists())
            self.assertEqual((base / folder / "VERSION").read_text(), "2027.01.05\n")
            self.assertFalse((base / folder / "quic_lib").exists())
        (self.repo / "desktop.py").write_text("invalid syntax!")
        result = self.deploy("--prefix", str(self.home), "--no-quic", success=False)
        self.assertIn("SyntaxError", result.stderr)

    def test_rsync_and_quic_installers(self):
        base = self.prepare_install()
        self.env["RSYNC_STATUS"] = "0"
        self.env["REAL_PYTHON"] = sys.executable
        self.stub("rsync", '''
echo "$@" >> "$HOME/rsync.log"
while [[ $1 == -* ]]; do
    if [[ $1 == -a ]]; then shift; else shift 2; fi
done
dest=${!#}
cp "${@:1:$#-1}" "$HOME/${dest#*:}"''')
        self.stub("python3", '''
if [[ $1 == -m && $2 == pip ]]; then
    echo "$@" >> "$HOME/pip.log"
elif [[ $1 != -B ]]; then
    exec "$REAL_PYTHON" "$@"
fi''')
        # Isolate PATH so a developer's own uv installation cannot run.
        for cmd in ("bash", "dirname", "uname", "mkdir", "cp", "chmod", "install",
                    "hostname", "cc", "cat"):
            (self.bin / cmd).symlink_to(shutil.which(cmd))
        self.env["PATH"] = str(self.bin)
        for name in ("pip", "uv"):
            if name == "uv":
                self.stub("uv", 'echo "$@" >> "$HOME/uv.log"')
            self.deploy("--prefix", str(self.home))
            args = (self.home / (name + ".log")).read_text()
            self.assertIn("--target " + str(base / "plasma1/quic_lib"), args)
            self.assertIn("aioquic", args)
        rsync = (self.home / "rsync.log").read_text()
        self.assertIn("StrictHostKeyChecking=yes", rsync)
        self.assertNotIn(".env", rsync)
