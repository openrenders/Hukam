#!/usr/bin/env python3
"""GTK4 shell with a WebKitGTK-rendered Hukam control panel."""

import json
import os
import subprocess
import sys
import threading
import tempfile
import threading
from pathlib import Path

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("WebKit", "6.0")
from gi.repository import GLib, Gtk, WebKit

ROOT = Path(os.environ.get("HUKAM_ROOT", Path(__file__).resolve().parents[2])).resolve()
sys.path.insert(0, str(ROOT / "src"))
from hukam.models import model_is_installed

CONFIG = ROOT / "config" / "config.json"
GUI_STATE = Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config")) / "hukam" / "gui.json"
WEB_DIR = ROOT / "gui"


def run_command(args, timeout=8):
	return subprocess.run(args, text=True, stdout=subprocess.PIPE,
		stderr=subprocess.STDOUT, check=False, timeout=timeout)


def read_config():
	data = json.loads(CONFIG.read_text(encoding="utf-8"))
	if not isinstance(data, dict) or not isinstance(data.get("commands"), list):
		raise ValueError("The configuration file has an invalid structure.")
	return data


def write_config(data):
	CONFIG.parent.mkdir(parents=True, exist_ok=True)
	temp_path = None
	try:
		with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=CONFIG.parent, delete=False) as file:
			json.dump(data, file, ensure_ascii=False, indent="\t")
			file.write("\n")
			temp_path = Path(file.name)
		temp_path.replace(CONFIG)
	finally:
		if temp_path is not None:
			temp_path.unlink(missing_ok=True)


class HukamWindow(Gtk.ApplicationWindow):
	def __init__(self, app):
		super().__init__(application=app, title="Hukam")
		self.window_state = self.read_window_state()
		self.set_default_size(
			max(860, int(self.window_state.get("width", 1040))),
			max(600, int(self.window_state.get("height", 760)))
		)
		self.set_decorated(False)
		self.connect("close-request", self.persist_window_state)

		self.manager = WebKit.UserContentManager()
		self.manager.connect("script-message-received::hukam", self.handle_message)
		if not self.manager.register_script_message_handler("hukam"):
			raise RuntimeError("Could not register the Hukam WebView bridge.")
		self.webview = WebKit.WebView.new_with_user_content_manager(self.manager)
		self.webview.set_hexpand(True)
		self.webview.set_vexpand(True)
		self.webview.load_uri((WEB_DIR / "index.html").as_uri())
		window_handle = Gtk.WindowHandle()
		window_handle.set_child(self.webview)
		self.set_child(window_handle)

	def read_window_state(self):
		try:
			data = json.loads(GUI_STATE.read_text(encoding="utf-8"))
			return data if isinstance(data, dict) else {}
		except (OSError, json.JSONDecodeError):
			return {}

	def persist_window_state(self, *_args):
		width, height = self.get_width(), self.get_height()
		if width > 0:
			self.window_state["width"] = width
		if height > 0:
			self.window_state["height"] = height
		GUI_STATE.parent.mkdir(parents=True, exist_ok=True)
		temp_path = None
		try:
			with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=GUI_STATE.parent, delete=False) as file:
				json.dump(self.window_state, file, indent="\t")
				file.write("\n")
				temp_path = Path(file.name)
			temp_path.replace(GUI_STATE)
		finally:
			if temp_path is not None:
				temp_path.unlink(missing_ok=True)
		return False

	def reply(self, request_id, result):
		payload = json.dumps(result, ensure_ascii=False)
		script = "window.hukam_response(" + json.dumps(request_id) + ", " + payload + ");"
		self.webview.evaluate_javascript(script, -1, None, None, None, None, None)

	def handle_message(self, _manager, message):
		try:
			request = json.loads(message.to_json(0))
			request_id = request.get("id")
			action = request.get("action")
			payload = request.get("payload") or {}
			if action == "install_sherpa":
				def worker():
					try:
						response = {"ok": True, "data": self.dispatch(action, payload)}
					except Exception as error:
						response = {"ok": False, "error": str(error)}
					GLib.idle_add(self.reply, request_id, response)
				threading.Thread(target=worker, daemon=True).start()
				return
			result = self.dispatch(action, payload)
			self.reply(request_id, {"ok": True, "data": result})
		except Exception as error:
			try:
				self.reply(request.get("id"), {"ok": False, "error": str(error)})
			except Exception:
				print("Hukam WebView bridge error:", error, file=sys.stderr)

	def dispatch(self, action, payload):
		if action == "window":
			command = payload.get("command")
			if command == "minimize":
				self.minimize()
			elif command == "maximize":
				self.unmaximize() if self.is_maximized() else self.maximize()
			elif command == "close":
				self.close()
			return {"maximized": self.is_maximized()}

		if action == "load":
			return {
				"config": read_config(),
				"backend_installed": model_is_installed(ROOT) and self.sherpa_runtime_installed(),
				"window": {"maximized": self.is_maximized()}
			}

		if action == "status":
			result = run_command(["systemctl", "--user", "is-active", "hukam.service"])
			return {"state": result.stdout.strip() or "unknown"}

		if action == "service":
			command = payload.get("command")
			if command not in ("start", "stop", "restart"):
				raise ValueError("Unsupported service action.")
			result = run_command(["systemctl", "--user", command, "hukam.service"], timeout=30)
			if result.returncode:
				raise RuntimeError(result.stdout.strip() or "Service action failed.")
			return {"message": "Service " + command + " requested."}

		if action == "logs":
			result = run_command([
				"journalctl", "--user", "-u", "hukam.service",
				"-n", "200", "--reverse", "--no-pager", "-o", "cat"
			])
			if result.returncode:
				raise RuntimeError(result.stdout.strip() or "Could not read service logs.")
			return {"text": result.stdout.rstrip() or
				"No Hukam service log entries yet. Start or restart the service to create messages."}

		if action == "save":
			data = payload.get("config")
			if not isinstance(data, dict) or not isinstance(data.get("commands"), list):
				raise ValueError("Invalid configuration data.")
			previous_backend = payload.get("previous_backend", "vosk")
			new_backend = data.get("recognition", {}).get("backend", "vosk")
			if new_backend == "sherpa" and not (
				model_is_installed(ROOT) and self.sherpa_runtime_installed()
			):
				raise ValueError("Install Sherpa-ONNX before switching to it.")
			write_config(data)
			if new_backend != previous_backend:
				result = run_command(["systemctl", "--user", "restart", "hukam.service"], timeout=30)
				if result.returncode:
					raise RuntimeError("Saved, but Hukam could not restart: " + result.stdout.strip())
			return {"message": "Saved. " + (
				"Hukam restarted with " + new_backend + "." if new_backend != previous_backend
				else "The running listener will reload the changes."
			)}

		if action == "install_sherpa":
			python = ROOT / ".venv" / "bin" / "python"
			if not python.is_file():
				raise RuntimeError("Hukam's Python environment is missing.")
			process = subprocess.Popen(
				[str(python), "-m", "hukam.models", "install-sherpa"],
				cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
			)
			output, _ = process.communicate()
			if process.returncode:
				raise RuntimeError(output.strip() or "Sherpa installation failed.")
			return {"message": output.strip() or "Sherpa-ONNX is ready."}

		raise ValueError("Unknown interface request.")

	def sherpa_runtime_installed(self):
		python = ROOT / ".venv" / "bin" / "python"
		if not python.is_file():
			return False
		try:
			result = subprocess.run(
				[str(python), "-c", "import numpy, click, sentencepiece, pypinyin, sherpa_onnx, sys, pathlib; assert pathlib.Path(sys.executable).with_name('sherpa-onnx-cli').is_file()"],
				stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=8
			)
			return result.returncode == 0
		except (OSError, subprocess.TimeoutExpired):
			return False


class HukamApplication(Gtk.Application):
	def __init__(self):
		super().__init__(application_id="org.openrenders.Hukam")

	def do_activate(self):
		window = self.props.active_window or HukamWindow(self)
		window.present()


if __name__ == "__main__":
	raise SystemExit(HukamApplication().run(None))
