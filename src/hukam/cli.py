"""Hukam command-line interface."""

import argparse
import os
import shutil
import subprocess
import sys
from pathlib import Path

from hukam import __version__


def find_root():
	override = os.environ.get("HUKAM_ROOT")
	if override:
		return Path(override).expanduser().resolve()
	for parent in Path(__file__).resolve().parents:
		if (parent / "config" / "config.example.json").is_file():
			return parent
	raise RuntimeError("Cannot locate Hukam's installation directory. Run ./install.sh again.")


def run_systemctl(action):
	if not shutil.which("systemctl"):
		raise RuntimeError("systemctl is unavailable; Hukam service commands require systemd.")
	return subprocess.run(
		["systemctl", "--user", action, "hukam.service"],
		check=True
	)


def main():
	parser = argparse.ArgumentParser(
		prog="hukam",
		description="Manage the Hukam local voice-command listener."
	)
	parser.add_argument("--version", action="version", version=f"Hukam {__version__}")
	subparsers = parser.add_subparsers(dest="action")
	for action in ("start", "stop", "restart", "enable", "disable"):
		subparsers.add_parser(action)
	for action in ("status", "logs", "run", "config", "repair", "doctor"):
		subparsers.add_parser(action)

	args = parser.parse_args()
	try:
		root = find_root()
		if args.action in ("start", "stop", "restart", "enable", "disable"):
			run_systemctl(args.action)
			print(f"Hukam service: {args.action} requested.")
			return 0
		if args.action == "status":
			return subprocess.run(
				["systemctl", "--user", "status", "--no-pager", "hukam.service"]
			).returncode
		if args.action == "logs":
			return subprocess.run(
				["journalctl", "--user", "-u", "hukam.service", "-f"]
			).returncode
		if args.action == "config":
			path = root / "config" / "config.json"
			print(path)
			if shutil.which("xdg-open"):
				subprocess.Popen(["xdg-open", str(path)])
			return 0
		if args.action == "repair":
			return subprocess.run(["bash", str(root / "install.sh"), "--repair"]).returncode
		if args.action == "doctor":
			checks = {
				"Python environment": root / ".venv" / "bin" / "python",
				"Vosk model": root / "model" / "vosk-model-small-en-us-0.15",
				"Configuration": root / "config" / "config.json",
				"Command launcher": Path.home() / ".local" / "bin" / "hukam",
				"User service": Path.home() / ".config" / "systemd" / "user" / "hukam.service"
			}
			failed = False
			for label, path in checks.items():
				ok = path.exists()
				print(f"[{'OK' if ok else 'MISSING'}] {label}: {path}")
				failed |= not ok
			return int(failed)
		if args.action == "run":
			from hukam.listener import HukamListener
			HukamListener(root).run()
			return 0
		parser.print_help()
		return 0
	except subprocess.CalledProcessError as error:
		print(
			f"ERROR: system command failed with exit status {error.returncode}. "
			"Try 'hukam status' or 'hukam repair'.",
			file=sys.stderr
		)
		return error.returncode or 1
	except (RuntimeError, OSError, ValueError) as error:
		print(f"ERROR: {error}", file=sys.stderr)
		return 1


if __name__ == "__main__":
	raise SystemExit(main())
