#!/usr/bin/env python3
"""Optional GTK4 command manager for the existing Hukam service."""

import json
import os
import shlex
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

import gi

gi.require_version("Gtk", "4.0")
from gi.repository import Gdk, GLib, Gtk

ROOT = Path(os.environ.get("HUKAM_ROOT", Path(__file__).resolve().parents[2])).resolve()
sys.path.insert(0, str(ROOT / "src"))
from hukam.models import model_is_installed

CONFIG = ROOT / "config" / "config.json"
GUI_STATE = Path(
	os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config")
) / "hukam" / "gui.json"


def read_window_state():
	try:
		state = json.loads(GUI_STATE.read_text(encoding="utf-8"))
		if not isinstance(state, dict):
			return {}
		return state
	except (OSError, json.JSONDecodeError):
		return {}


def write_window_state(state):
	GUI_STATE.parent.mkdir(parents=True, exist_ok=True)
	temp_path = None
	try:
		with tempfile.NamedTemporaryFile(
			"w", encoding="utf-8", dir=GUI_STATE.parent, delete=False
		) as file:
			json.dump(state, file, indent="\t")
			file.write("\n")
			temp_path = Path(file.name)
		temp_path.replace(GUI_STATE)
	finally:
		if temp_path is not None and temp_path.exists():
			temp_path.unlink()


def run_command(args, timeout=8):
	return subprocess.run(
		args,
		text=True,
		stdout=subprocess.PIPE,
		stderr=subprocess.STDOUT,
		check=False,
		timeout=timeout
	)


def read_config():
	data = json.loads(CONFIG.read_text(encoding="utf-8"))
	if not isinstance(data, dict):
		raise ValueError("The configuration root must be an object.")
	commands = data.get("commands")
	if not isinstance(commands, list):
		raise ValueError("The commands setting must be a list.")
	return data


class Window(Gtk.ApplicationWindow):
	def __init__(self, app):
		super().__init__(application=app, title="Hukam")
		self.window_state = read_window_state()
		width = max(860, int(self.window_state.get("width", 1040)))
		height = max(600, int(self.window_state.get("height", 760)))
		self.set_default_size(width, height)
		self.commands = []
		self.config_data = {}
		self.log_revealed = bool(self.window_state.get("logs_visible", False))
		self.connect("close-request", self.persist_window_state)
		self.connect("notify::width", self.update_compact_controls)

		provider = Gtk.CssProvider()
		provider.load_from_data(
			"""
			.hukam_window_bar {
				min-height: 32px;
				padding: 0 3px;
			}
			.hukam_window_bar button,
			.hukam_window_bar dropdown {
				min-height: 26px;
				padding: 0 5px;
			}
			.hukam_window_bar label {
				font-size: 0.9em;
			}
			windowhandle {
				padding: 0;
			}
			textview.view text selection,
			textview.view:focus text selection {
				background-color: #1f6feb;
				color: #ffffff;
			}
			"""
		)
		Gtk.StyleContext.add_provider_for_display(
			Gdk.Display.get_default(),
			provider,
			Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
		)

		self.set_titlebar(None)
		self.show_native_titlebar = bool(self.window_state.get("show_native_titlebar", False))
		self.set_decorated(self.show_native_titlebar)

		self.backend_dropdown = Gtk.DropDown.new_from_strings(["Vosk", "Sherpa-ONNX"])
		self.backend_dropdown.set_tooltip_text("Choose the speech-recognition backend.")
		self.backend_dropdown.connect("notify::selected", self.backend_changed)

		self.download_button = Gtk.Button(label="Download")
		self.download_button.set_tooltip_text(
			"Install the optional Sherpa-ONNX runtime and English keyword model."
		)
		self.download_button.connect("clicked", self.download_sherpa)

		self.backend_status = Gtk.Label(label="")
		self.backend_status.add_css_class("dim-label")
		self.backend_status.add_css_class("caption")

		self.service_buttons = {}
		self.service_button_labels = {}
		for label, action, icon_name in (
			("Start", "start", "media-playback-start-symbolic"),
			("Stop", "stop", "media-playback-stop-symbolic"),
			("Restart", "restart", "view-refresh-symbolic")
		):
			button = Gtk.Button()
			button_content = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=5)
			icon = Gtk.Image.new_from_icon_name(icon_name)
			button_content.append(icon)
			button_label = Gtk.Label(label=label)
			button_content.append(button_label)
			button.set_child(button_content)
			button.set_tooltip_text(label + " Hukam service")
			button.connect("clicked", self.service_action, action)
			self.service_buttons[action] = button
			self.service_button_labels[action] = button_label

		root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
		root.set_margin_top(4)
		root.set_margin_bottom(4)
		root.set_margin_start(6)
		root.set_margin_end(6)
		self.set_child(root)

		window_handle = Gtk.WindowHandle()
		window_bar = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=5)
		window_bar.add_css_class("hukam_window_bar")
		window_title = Gtk.Label(label="Hukam")
		window_title.set_hexpand(True)
		window_title.set_halign(Gtk.Align.START)
		window_bar.append(window_title)
		window_bar.append(self.backend_dropdown)
		window_bar.append(self.download_button)
		window_bar.append(self.backend_status)

		minimize_button = Gtk.Button()
		minimize_button.set_icon_name("window-minimize-symbolic")
		minimize_button.set_tooltip_text("Minimize")
		minimize_button.connect("clicked", lambda _button: self.minimize())
		window_bar.append(minimize_button)

		self.maximize_button = Gtk.Button()
		self.maximize_button.set_icon_name("window-maximize-symbolic")
		self.maximize_button.set_tooltip_text("Maximize")
		self.maximize_button.connect("clicked", self.toggle_maximize)
		window_bar.append(self.maximize_button)

		close_button = Gtk.Button()
		close_button.set_icon_name("window-close-symbolic")
		close_button.set_tooltip_text("Close Hukam")
		close_button.connect("clicked", lambda _button: self.close())
		window_bar.append(close_button)
		window_handle.set_child(window_bar)
		root.append(window_handle)

		brand = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
		title = Gtk.Label(label="Your voice commands")
		title.add_css_class("title-3")
		title.set_halign(Gtk.Align.START)
		brand.append(title)
		tagline = Gtk.Label(label="حکم دو، کام لو۔")
		tagline.set_halign(Gtk.Align.START)
		tagline.add_css_class("dim-label")
		brand.append(tagline)
		root.append(brand)

		service_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=4)
		self.status = Gtk.Label(label="Checking service…")
		self.status.set_halign(Gtk.Align.START)
		self.status.set_hexpand(True)
		service_row.append(self.status)
		for action in ("start", "stop", "restart"):
			service_row.append(self.service_buttons[action])
		root.append(service_row)

		self.body = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=5)
		self.body.set_vexpand(True)
		root.append(self.body)

		main_panel = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
		main_panel.set_hexpand(True)
		main_panel.set_vexpand(True)
		self.body.append(main_panel)

		toolbar = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
		section_title = Gtk.Label(label="Commands")
		section_title.add_css_class("title-2")
		section_title.set_halign(Gtk.Align.START)
		section_title.set_hexpand(True)
		toolbar.append(section_title)
		add_command = Gtk.Button(label="＋ Add command")
		add_command.add_css_class("suggested-action")
		add_command.connect("clicked", self.add_command)
		toolbar.append(add_command)
		self.logs_toggle = Gtk.ToggleButton(label="Logs")
		self.logs_toggle.set_tooltip_text("Show or hide recent service logs")
		self.logs_toggle.connect("toggled", self.toggle_logs)
		toolbar.append(self.logs_toggle)
		main_panel.append(toolbar)

		self.command_list = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
		self.command_scroll = Gtk.ScrolledWindow()
		self.command_scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
		self.command_scroll.set_child(self.command_list)
		self.command_scroll.set_vexpand(True)
		main_panel.append(self.command_scroll)

		options = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
		self.native_titlebar_toggle = Gtk.CheckButton(label="Native title bar")
		self.native_titlebar_toggle.set_active(self.show_native_titlebar)
		self.native_titlebar_toggle.set_tooltip_text(
			"Show the desktop's native window decorations in addition to the compact Hukam controls."
		)
		self.native_titlebar_toggle.connect("toggled", self.toggle_native_titlebar)
		options.append(self.native_titlebar_toggle)
		self.debug_switch = Gtk.Switch()
		self.debug_switch.set_valign(Gtk.Align.CENTER)
		options.append(self.debug_switch)
		debug_label = Gtk.Label(label="Debug")
		debug_label.set_halign(Gtk.Align.START)
		debug_label.set_hexpand(True)
		debug_label.set_tooltip_text("Log unrestricted partial and final transcripts")
		options.append(debug_label)

		self.threshold_row = Gtk.Box(
			orientation=Gtk.Orientation.HORIZONTAL, spacing=6
		)
		self.threshold_label = Gtk.Label(label="Min. word confidence")
		self.threshold_row.append(self.threshold_label)
		self.confidence_spin = Gtk.SpinButton.new_with_range(0.0, 1.0, 0.05)
		self.confidence_spin.set_digits(2)
		self.confidence_spin.set_numeric(True)
		self.confidence_spin.set_value(0.65)
		self.confidence_spin.set_tooltip_text(
			"Reject a command if any recognized word scores below this value."
		)
		self.threshold_row.append(self.confidence_spin)
		self.sherpa_threshold_spin = Gtk.SpinButton.new_with_range(0.0, 1.0, 0.05)
		self.sherpa_threshold_spin.set_digits(2)
		self.sherpa_threshold_spin.set_numeric(True)
		self.sherpa_threshold_spin.set_value(0.25)
		self.sherpa_threshold_spin.set_tooltip_text(
			"Higher values make keyword detection more selective."
		)
		self.threshold_row.append(self.sherpa_threshold_spin)
		options.append(self.threshold_row)

		self.save_button = Gtk.Button(label="Save")
		self.save_button.add_css_class("suggested-action")
		self.save_button.connect("clicked", self.save_config)
		options.append(self.save_button)
		main_panel.append(options)

		self.feedback = Gtk.Label(label="Loading configuration…")
		self.feedback.set_halign(Gtk.Align.START)
		self.feedback.add_css_class("dim-label")
		main_panel.append(self.feedback)

		self.log_sidebar = Gtk.Revealer()
		self.log_sidebar.set_transition_type(Gtk.RevealerTransitionType.SLIDE_LEFT)
		self.log_sidebar.set_transition_duration(180)
		self.log_sidebar.set_reveal_child(False)
		self.log_sidebar.set_size_request(320, -1)
		self.body.append(self.log_sidebar)

		log_panel = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
		log_panel.set_size_request(320, -1)
		log_heading = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
		log_title = Gtk.Label(label="Recent activity")
		log_title.add_css_class("title-2")
		log_title.set_halign(Gtk.Align.START)
		log_title.set_hexpand(True)
		log_heading.append(log_title)
		refresh_logs = Gtk.Button(label="Refresh")
		refresh_logs.connect("clicked", lambda _button: self.refresh_logs())
		log_heading.append(refresh_logs)
		log_panel.append(log_heading)

		self.log_buffer = Gtk.TextBuffer()
		self.log_view = Gtk.TextView(buffer=self.log_buffer)
		self.log_view.add_css_class("log-view")
		self.log_view.set_editable(False)
		self.log_view.set_cursor_visible(True)
		self.log_view.set_can_focus(True)
		self.log_view.set_monospace(True)
		self.log_view.set_wrap_mode(Gtk.WrapMode.NONE)
		self.log_view.set_left_margin(6)
		self.log_view.set_right_margin(6)
		log_scroll = Gtk.ScrolledWindow()
		log_scroll.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
		log_scroll.set_child(self.log_view)
		log_scroll.set_vexpand(True)
		log_panel.append(log_scroll)
		self.log_sidebar.set_child(log_panel)
		self.logs_toggle.set_active(self.log_revealed)
		self.log_sidebar.set_reveal_child(self.log_revealed)

		self.update_compact_controls()
		self.load_config()
		self.refresh_status()
		self.refresh_logs()
		GLib.timeout_add_seconds(3, self.refresh_status)
		GLib.timeout_add_seconds(2, self.poll_logs)

	def toggle_maximize(self, _button):
		if self.is_maximized():
			self.unmaximize()
			self.maximize_button.set_icon_name("window-maximize-symbolic")
			self.maximize_button.set_tooltip_text("Maximize")
		else:
			self.maximize()
			self.maximize_button.set_icon_name("window-restore-symbolic")
			self.maximize_button.set_tooltip_text("Restore")

	def toggle_native_titlebar(self, button):
		self.show_native_titlebar = button.get_active()
		self.set_decorated(self.show_native_titlebar)
		self.window_state["show_native_titlebar"] = self.show_native_titlebar
		try:
			write_window_state(self.window_state)
		except OSError as error:
			self.set_feedback("Could not save window preferences: " + str(error), True)

	def update_compact_controls(self, *_args):
		width = self.get_width()
		show_labels = width <= 0 or width >= 900
		for label in self.service_button_labels.values():
			label.set_visible(show_labels)

	def sherpa_installed(self):
		python = ROOT / ".venv" / "bin" / "python"
		if not model_is_installed(ROOT) or not python.is_file():
			return False
		try:
			result = subprocess.run(
				[str(python), "-c", "import pathlib, numpy, click, sentencepiece, pypinyin, sherpa_onnx, sys; assert pathlib.Path(sys.executable).with_name('sherpa-onnx-cli').is_file()"],
				stdout=subprocess.DEVNULL,
				stderr=subprocess.DEVNULL,
				check=False,
				timeout=8
			)
			return result.returncode == 0
		except (OSError, subprocess.TimeoutExpired):
			return False

	def backend_changed(self, _dropdown, _param):
		self.update_backend_controls()

	def update_backend_controls(self):
		sherpa_selected = self.backend_dropdown.get_selected() == 1
		self.threshold_label.set_text(
			"Sherpa trigger threshold" if sherpa_selected else "Min. word confidence"
		)
		self.threshold_label.set_tooltip_text(
			"Higher values make keyword detection more selective."
			if sherpa_selected else
			"Every recognized word must meet this confidence score before a command runs."
		)
		self.confidence_spin.set_visible(not sherpa_selected)
		self.sherpa_threshold_spin.set_visible(sherpa_selected)
		installed = self.sherpa_installed() if sherpa_selected else False
		self.download_button.set_visible(sherpa_selected and not installed)
		if sherpa_selected:
			self.backend_status.set_text(
				"Sherpa is ready." if installed else "Optional model/runtime not installed."
			)
		else:
			self.backend_status.set_text("Vosk is included.")

	def download_sherpa(self, _button):
		self.download_button.set_sensitive(False)
		self.download_button.set_label("Installing…")
		self.backend_status.set_text("Preparing the optional Sherpa-ONNX backend…")

		def worker():
			python = ROOT / ".venv" / "bin" / "python"
			try:
				process = subprocess.Popen(
					[str(python), "-m", "hukam.models", "install-sherpa"],
					cwd=ROOT,
					stdout=subprocess.PIPE,
					stderr=subprocess.STDOUT,
					text=True,
					bufsize=1
				)
				if process.stdout is not None:
					for line in process.stdout:
						message = line.strip()
						if message:
							GLib.idle_add(self.backend_status.set_text, message)
				return_code = process.wait()
				GLib.idle_add(self.finish_sherpa_download, return_code, "")
			except OSError as error:
				GLib.idle_add(self.finish_sherpa_download, 1, str(error))

		threading.Thread(target=worker, daemon=True).start()

	def finish_sherpa_download(self, return_code, error):
		self.download_button.set_sensitive(True)
		self.download_button.set_label("Download")
		if return_code == 0 and self.sherpa_installed():
			self.update_backend_controls()
			self.backend_status.set_text("Sherpa is ready. Save to switch to it.")
		else:
			self.download_button.set_visible(
				self.backend_dropdown.get_selected() == 1
			)
			self.backend_status.set_text(
				error or "Installation failed. Check the application logs."
			)
		return GLib.SOURCE_REMOVE

	def set_feedback(self, message, error=False):
		self.feedback.set_text(message)
		self.feedback.remove_css_class("error")
		self.feedback.remove_css_class("success")
		self.feedback.add_css_class("error" if error else "success")

	def refresh_status(self):
		try:
			result = run_command(["systemctl", "--user", "is-active", "hukam.service"])
			state = result.stdout.strip() or "unknown"
			self.status.set_text("●  Service: " + state)
			self.status.remove_css_class("error")
			self.status.remove_css_class("success")
			self.status.add_css_class("success" if state == "active" else "error")
			self.service_buttons["start"].set_sensitive(state not in ("active", "activating", "reloading"))
			self.service_buttons["stop"].set_sensitive(state in ("active", "activating", "reloading"))
			self.service_buttons["restart"].set_sensitive(state == "active")
		except (OSError, subprocess.TimeoutExpired) as error:
			self.status.set_text("Service status unavailable: " + str(error))
			self.status.add_css_class("error")
		return GLib.SOURCE_CONTINUE

	def service_action(self, _button, action):
		try:
			result = run_command(["systemctl", "--user", action, "hukam.service"])
			if result.returncode:
				self.set_feedback(result.stdout.strip() or "Service action failed.", True)
			else:
				self.set_feedback("Service " + action + " requested.")
			self.refresh_status()
			self.refresh_logs()
		except (OSError, subprocess.TimeoutExpired) as error:
			self.set_feedback(str(error), True)

	def toggle_logs(self, button):
		self.log_revealed = button.get_active()
		self.log_sidebar.set_reveal_child(self.log_revealed)
		self.window_state["logs_visible"] = self.log_revealed
		self.window_state["show_native_titlebar"] = self.show_native_titlebar
		try:
			write_window_state(self.window_state)
		except OSError as error:
			self.set_feedback("Could not save window preferences: " + str(error), True)
		if self.log_revealed:
			self.refresh_logs()

	def persist_window_state(self, _window):
		width = self.get_width()
		height = self.get_height()
		if width > 0:
			self.window_state["width"] = width
		if height > 0:
			self.window_state["height"] = height
		self.window_state["logs_visible"] = self.log_revealed
		try:
			write_window_state(self.window_state)
		except OSError as error:
			print("Could not save Hukam GUI preferences:", error, file=sys.stderr)
		return False

	def poll_logs(self):
		self.refresh_logs()
		return GLib.SOURCE_CONTINUE

	def refresh_logs(self):
		try:
			result = run_command([
				"journalctl", "--user", "-u", "hukam.service",
				"-n", "200", "--reverse", "--no-pager", "-o", "cat"
			])
			if result.returncode:
				content = (
					"Could not read Hukam service logs (journalctl exit "
					f"{result.returncode}):\n{result.stdout.strip() or 'No diagnostic output.'}"
				)
			elif result.stdout.strip():
				content = result.stdout.rstrip()
			else:
				content = (
					"No Hukam service log entries yet.\n\n"
					"Start or restart the service to create service messages. "
				"Enable Debug and save to include speech-recognition transcripts."
				)
			if self.log_buffer.get_has_selection():
				return
			current = self.log_buffer.get_text(
				self.log_buffer.get_start_iter(),
				self.log_buffer.get_end_iter(),
				True
			)
			if current == content:
				return
			self.log_buffer.set_text(content)
			start = self.log_buffer.get_start_iter()
			self.log_buffer.place_cursor(start)
			self.log_view.scroll_to_iter(start, 0.0, False, 0.0, 0.0)
		except Exception as error:
			self.log_buffer.set_text(
				"Log refresh failed (" + type(error).__name__ + "):\n" + str(error)
			)

	def load_config(self):
		try:
			self.config_data = read_config()
			self.commands = []
			for entry in self.config_data.get("commands", []):
				self.commands.append({
					"command": shlex.join(entry.get("command", [])),
					"phrases": list(entry.get("phrases", [])),
					"phrase_rows": []
				})
			self.debug_switch.set_active(bool(self.config_data.get("debug", False)))
			recognition = self.config_data.get("recognition", {})
			self.backend_dropdown.set_selected(
				1 if recognition.get("backend", "vosk") == "sherpa" else 0
			)
			self.confidence_spin.set_value(
				float(recognition.get("confidence_threshold", 0.65))
			)
			self.sherpa_threshold_spin.set_value(
				float(recognition.get("sherpa_threshold", 0.25))
			)
			self.update_backend_controls()
			self.render_commands()
			self.set_feedback("Configuration loaded.")
		except (OSError, json.JSONDecodeError, ValueError) as error:
			self.set_feedback("Could not load configuration: " + str(error), True)

	def sync_editor(self):
		for item in self.commands:
			if "command_entry" not in item:
				continue
			item["command"] = item["command_entry"].get_text()
			item["phrases"] = [
				row["entry"].get_text() for row in item["phrase_rows"]
			]

	def add_command(self, _button):
		self.sync_editor()
		self.commands.append({"command": "", "phrases": [""], "phrase_rows": []})
		self.render_commands()
		self.set_feedback("New command added. Set its command and trigger phrase before saving.")

	def remove_command(self, _button, item):
		self.sync_editor()
		if item in self.commands:
			self.commands.remove(item)
			self.render_commands()
			self.set_feedback("Command removed. Save changes to apply.")

	def add_phrase(self, _button, item):
		self.sync_editor()
		item["phrases"].append("")
		self.render_commands()

	def remove_phrase(self, _button, item, phrase_row):
		self.sync_editor()
		if phrase_row in item["phrase_rows"]:
			item["phrase_rows"].remove(phrase_row)
			item["phrases"] = [
				row["entry"].get_text() for row in item["phrase_rows"]
			]
			self.render_commands()

	def render_commands(self):
		child = self.command_list.get_first_child()
		while child is not None:
			next_child = child.get_next_sibling()
			self.command_list.remove(child)
			child = next_child

		if not self.commands:
			empty = Gtk.Label(label="No commands yet. Add one to get started.")
			empty.set_margin_top(16)
			empty.add_css_class("dim-label")
			self.command_list.append(empty)

		for index, item in enumerate(self.commands, start=1):
			card = Gtk.Frame()
			card.add_css_class("card")
			content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
			content.set_margin_top(5)
			content.set_margin_bottom(5)
			content.set_margin_start(5)
			content.set_margin_end(5)
			card.set_child(content)

			top = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
			name = Gtk.Label(label="Command " + str(index))
			name.add_css_class("heading")
			name.set_halign(Gtk.Align.START)
			name.set_hexpand(True)
			top.append(name)
			remove = Gtk.Button(label="Remove")
			remove.add_css_class("destructive-action")
			remove.connect("clicked", self.remove_command, item)
			top.append(remove)
			content.append(top)

			command_label = Gtk.Label(label="Command to run")
			command_label.set_halign(Gtk.Align.START)
			command_label.add_css_class("dim-label")
			content.append(command_label)
			command_entry = Gtk.Entry()
			command_entry.set_placeholder_text("/usr/bin/notify-send Hukam 'Command received'")
			command_entry.set_text(item["command"])
			command_entry.set_tooltip_text("Executable and arguments. Quotes are supported; shell syntax is not.")
			content.append(command_entry)
			item["command_entry"] = command_entry

			phrase_header = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
			phrase_label = Gtk.Label(label="Spoken trigger phrases")
			phrase_label.set_halign(Gtk.Align.START)
			phrase_label.set_hexpand(True)
			phrase_header.append(phrase_label)
			add_phrase = Gtk.Button(label="＋ Add phrase")
			add_phrase.connect("clicked", self.add_phrase, item)
			phrase_header.append(add_phrase)
			content.append(phrase_header)

			item["phrase_rows"] = []
			for phrase in item["phrases"]:
				row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=4)
				entry = Gtk.Entry()
				entry.set_placeholder_text("e.g. open my editor")
				entry.set_text(phrase)
				entry.set_hexpand(True)
				row.append(entry)
				remove_phrase = Gtk.Button(label="×")
				remove_phrase.set_tooltip_text("Remove this phrase")
				row_model = {"widget": row, "entry": entry}
				remove_phrase.connect("clicked", self.remove_phrase, item, row_model)
				row.append(remove_phrase)
				content.append(row)
				item["phrase_rows"].append(row_model)

			self.command_list.append(card)

	def collect_config(self):
		data = dict(self.config_data)
		commands = []
		seen_phrases = set()
		for index, item in enumerate(self.commands, start=1):
			command_text = item["command_entry"].get_text().strip()
			try:
				command = shlex.split(command_text)
			except ValueError as error:
				raise ValueError(f"Command {index}: {error}") from error
			if not command or not all(part.strip() for part in command):
				raise ValueError(f"Command {index}: enter an executable and any arguments.")

			phrases = []
			for phrase_row in item["phrase_rows"]:
				phrase = phrase_row["entry"].get_text().strip()
				if not phrase:
					continue
				normalized = " ".join(phrase.casefold().split())
				if normalized in seen_phrases:
					raise ValueError(f"The trigger phrase {phrase!r} is duplicated.")
				seen_phrases.add(normalized)
				phrases.append(phrase)
			if not phrases:
				raise ValueError(f"Command {index}: add at least one trigger phrase.")
			item["command"] = command_text
			item["phrases"] = phrases
			commands.append({"phrases": phrases, "command": command})

		if not commands:
			raise ValueError("Add at least one command before saving.")
		data["commands"] = commands
		data["debug"] = self.debug_switch.get_active()
		backend = "sherpa" if self.backend_dropdown.get_selected() == 1 else "vosk"
		if backend == "sherpa" and not self.sherpa_installed():
			raise ValueError("Download and install Sherpa-ONNX before switching to it.")
		data["recognition"] = {
			"backend": backend,
			"confidence_threshold": self.confidence_spin.get_value(),
			"sherpa_threshold": self.sherpa_threshold_spin.get_value()
		}
		return data

	def save_config(self, _button):
		try:
			previous_backend = self.config_data.get("recognition", {}).get("backend", "vosk")
			data = self.collect_config()
			new_backend = data["recognition"]["backend"]
			CONFIG.parent.mkdir(parents=True, exist_ok=True)
			temp_path = None
			try:
				with tempfile.NamedTemporaryFile(
					"w", encoding="utf-8", dir=CONFIG.parent, delete=False
				) as file:
					json.dump(data, file, ensure_ascii=False, indent="\t")
					file.write("\n")
					temp_path = Path(file.name)
				temp_path.replace(CONFIG)
			finally:
				if temp_path is not None and temp_path.exists():
					temp_path.unlink()
			self.config_data = data
			if new_backend != previous_backend:
				result = run_command(["systemctl", "--user", "restart", "hukam.service"], timeout=30)
				if result.returncode:
					self.set_feedback(
						"Saved, but the service could not restart. Restart Hukam manually.",
						True
					)
				else:
					self.set_feedback("Saved. Hukam restarted with " + new_backend + ".")
			else:
				self.set_feedback(
					"Saved. The running listener will reload these changes automatically."
				)
			self.update_backend_controls()
		except (OSError, ValueError) as error:
			self.set_feedback("Changes not saved: " + str(error), True)


class Application(Gtk.Application):
	def __init__(self):
		super().__init__(application_id="org.openrenders.Hukam")

	def do_activate(self):
		window = self.props.active_window or Window(self)
		window.present()


if __name__ == "__main__":
	raise SystemExit(Application().run(None))
