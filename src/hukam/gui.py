#!/usr/bin/env python3
"""Optional GTK4 control panel for the existing Hukam systemd service."""

import json
import os
import subprocess
import tempfile
from pathlib import Path

import gi

gi.require_version("Gtk", "4.0")
from gi.repository import GLib, Gtk

ROOT = Path(os.environ.get("HUKAM_ROOT", Path(__file__).resolve().parents[2])).resolve()
CONFIG = ROOT / "config" / "config.json"


def command(args):
	return subprocess.run(args, text=True, stdout=subprocess.PIPE,
		stderr=subprocess.STDOUT, check=False, timeout=8)


class Window(Gtk.ApplicationWindow):
	def __init__(self, app):
		super().__init__(application=app, title="Hukam")
		self.set_default_size(760, 560)
		layout = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
		layout.set_margin_top(18)
		layout.set_margin_bottom(18)
		layout.set_margin_start(18)
		layout.set_margin_end(18)
		self.set_child(layout)

		title = Gtk.Label(label="Hukam")
		title.add_css_class("title-1")
		title.set_halign(Gtk.Align.START)
		layout.append(title)
		tagline = Gtk.Label(label="حکم دو، کام لو۔")
		tagline.set_halign(Gtk.Align.START)
		layout.append(tagline)

		status_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
		self.status = Gtk.Label(label="Checking service…")
		self.status.set_halign(Gtk.Align.START)
		self.status.set_hexpand(True)
		status_row.append(self.status)
		refresh = Gtk.Button(label="Refresh")
		refresh.connect("clicked", lambda _b: self.refresh_status())
		status_row.append(refresh)
		layout.append(status_row)

		controls = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
		for label, action in (("Start", "start"), ("Stop", "stop"), ("Restart", "restart")):
			button = Gtk.Button(label=label)
			button.connect("clicked", self.service_action, action)
			controls.append(button)
		layout.append(controls)

		tabs = Gtk.Notebook()
		tabs.set_vexpand(True)
		layout.append(tabs)

		config_page = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
		self.config_buffer = Gtk.TextBuffer()
		self.config_view = Gtk.TextView(buffer=self.config_buffer)
		self.config_view.set_monospace(True)
		scroll = Gtk.ScrolledWindow()
		scroll.set_child(self.config_view)
		scroll.set_vexpand(True)
		config_page.append(scroll)
		buttons = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
		save = Gtk.Button(label="Save configuration")
		save.connect("clicked", self.save_config)
		reload_file = Gtk.Button(label="Reload file")
		reload_file.connect("clicked", lambda _b: self.load_config())
		buttons.append(save)
		buttons.append(reload_file)
		config_page.append(buttons)
		tabs.append_page(config_page, Gtk.Label(label="Configuration"))

		log_page = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
		self.log_buffer = Gtk.TextBuffer()
		self.log_view = Gtk.TextView(buffer=self.log_buffer)
		self.log_view.set_editable(False)
		self.log_view.set_cursor_visible(False)
		self.log_view.set_monospace(True)
		log_scroll = Gtk.ScrolledWindow()
		log_scroll.set_child(self.log_view)
		log_scroll.set_vexpand(True)
		log_page.append(log_scroll)
		log_refresh = Gtk.Button(label="Refresh logs")
		log_refresh.connect("clicked", lambda _b: self.refresh_logs())
		log_page.append(log_refresh)
		tabs.append_page(log_page, Gtk.Label(label="Service log"))

		self.load_config()
		self.refresh_status()
		self.refresh_logs()
		GLib.timeout_add_seconds(4, self.refresh_status)

	def message(self, text, error=False):
		self.status.set_text(text)
		self.status.remove_css_class("success")
		self.status.remove_css_class("error")
		self.status.add_css_class("error" if error else "success")

	def refresh_status(self):
		try:
			result = command(["systemctl", "--user", "is-active", "hukam.service"])
			state = result.stdout.strip() or "unknown"
			self.message("Service: " + state, state != "active")
		except (OSError, subprocess.TimeoutExpired) as error:
			self.message(str(error), True)
		return GLib.SOURCE_CONTINUE

	def service_action(self, _button, action):
		try:
			result = command(["systemctl", "--user", action, "hukam.service"])
			if result.returncode:
				self.message(result.stdout.strip() or "Service action failed.", True)
			else:
				self.message("Hukam: " + action + " requested.")
			self.refresh_status()
			self.refresh_logs()
		except (OSError, subprocess.TimeoutExpired) as error:
			self.message(str(error), True)

	def load_config(self):
		try:
			content = CONFIG.read_text(encoding="utf-8")
			json.loads(content)
			self.config_buffer.set_text(content)
			self.message("Configuration loaded.")
		except (OSError, json.JSONDecodeError) as error:
			self.message("Could not load configuration: " + str(error), True)

	def save_config(self, _button):
		start = self.config_buffer.get_start_iter()
		end = self.config_buffer.get_end_iter()
		content = self.config_buffer.get_text(start, end, True)
		try:
			data = json.loads(content)
			if not isinstance(data, dict) or not isinstance(data.get("commands"), list) or not data["commands"]:
				raise ValueError("Expected a non-empty commands array.")
			with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=CONFIG.parent, delete=False) as file:
				file.write(json.dumps(data, ensure_ascii=False, indent="\t") + "\n")
				temp_path = Path(file.name)
			temp_path.replace(CONFIG)
			self.message("Saved. The listener will reload the configuration automatically.")
		except (OSError, json.JSONDecodeError, ValueError) as error:
			self.message("Configuration not saved: " + str(error), True)

	def refresh_logs(self):
		try:
			result = command(["journalctl", "--user", "-u", "hukam.service", "-n", "120", "--no-pager"])
			self.log_buffer.set_text(result.stdout.strip() or "No service log entries yet.")
		except (OSError, subprocess.TimeoutExpired) as error:
			self.log_buffer.set_text("Could not read logs: " + str(error))


class Application(Gtk.Application):
	def __init__(self):
		super().__init__(application_id="org.openrenders.Hukam")

	def do_activate(self):
		window = self.props.active_window or Window(self)
		window.present()


if __name__ == "__main__":
	raise SystemExit(Application().run(None))
