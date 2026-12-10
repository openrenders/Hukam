#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
GUI_OVERRIDE="auto"
if [[ "$#" -gt 1 ]]; then
	printf 'Usage: bash install.sh [--with-gui|--without-gui]\n' >&2
	exit 2
fi
if [[ "$#" -eq 1 ]]; then
	case "$1" in
		--with-gui) GUI_OVERRIDE="enabled" ;;
		--without-gui) GUI_OVERRIDE="disabled" ;;
		--help|-h) printf 'Usage: bash install.sh [--with-gui|--without-gui]\n'; exit 0 ;;
		*) printf 'Unknown option: %s\\n' "$1" >&2; exit 2 ;;
	esac
fi
LOG_DIR="$ROOT_DIR/logs"
LOG_FILE="$LOG_DIR/install.log"
VENV_DIR="$ROOT_DIR/.venv"
MODEL_DIR="$ROOT_DIR/model/vosk-model-small-en-us-0.15"
MODEL_ARCHIVE="$ROOT_DIR/model/.vosk-model-small-en-us-0.15.zip"
TEMP_MODEL="$ROOT_DIR/model/.model-extract"
CONFIG_DIR="$ROOT_DIR/config"
USER_BIN="$HOME/.local/bin"
BASH_COMPLETION_DIR="$HOME/.local/share/bash-completion/completions"
USER_SERVICE_DIR="$HOME/.config/systemd/user"
LAUNCHER="$USER_BIN/hukam"
SERVICE_FILE="$USER_SERVICE_DIR/hukam.service"
MODEL_URL="https://huggingface.co/rhasspy/vosk-models/resolve/e7ac2109d134b5f2404ba95389b2fb51916d4cab/en/vosk-model-small-en-us-0.15.zip"
MODEL_SHA256="30f26242c4eb449f948e42cb302dd7a686cb29a3423a8367f99ff41780942498"

mkdir -p "$LOG_DIR" "$ROOT_DIR/model" "$CONFIG_DIR" "$USER_BIN" "$USER_SERVICE_DIR" "$BASH_COMPLETION_DIR"
touch "$LOG_FILE"
exec > >(tee >(sed -u -E 's/\x1B\[[0-9;]*[[:alpha:]]//g' >> "$LOG_FILE")) 2>&1
COLOR=false
if [[ -t 1 && ! -v NO_COLOR ]]; then
	COLOR=true
	RED=

fail() {
	if [[ -t 2 && ! -v NO_COLOR ]]; then
		printf '\033[31;1m\nERROR:\033[0m %s\n' "$1" >&2
	else
		printf '\nERROR: %s\n' "$1" >&2
	fi
	printf 'Fix the issue and rerun: bash "%s/install.sh"\n' "$ROOT_DIR" >&2
	printf 'Installer log: %s\n' "$LOG_FILE" >&2
	exit 1
}

on_error() {
	local code=$?
	printf '\nERROR: installation stopped during "%s" near line %s (exit %s).\n' "$CURRENT_STEP" "${BASH_LINENO[0]:-unknown}" "$code" >&2
	printf 'Completed steps and existing user data have been preserved. Rerun the installer to resume.\n' >&2
	printf 'Log: %s\n' "$LOG_FILE" >&2
	exit "$code"
}
trap on_error ERR

for tool in curl unzip sha256sum systemctl; do
	command -v "$tool" >/dev/null 2>&1 || fail "Required command '$tool' is missing. Install it with your Linux distribution's package manager."
done

PYTHON=""
for candidate in python3.13 python3.12 python3.11 python3.10; do
	if command -v "$candidate" >/dev/null 2>&1; then
		PYTHON="$candidate"
		break
	fi
done
[[ -n "$PYTHON" ]] || fail "Hukam currently requires Python 3.10–3.13. Python 3.14 is not supported by this dependency set yet."

step "Checking source directory"
[[ -f "$ROOT_DIR/pyproject.toml" && -d "$ROOT_DIR/src/hukam" ]] || fail "The source tree is incomplete. Run this installer from the cloned Hukam directory."
status ok "Source tree found."
printf 'Hukam directory: %s\n' "$ROOT_DIR"

step "Creating or repairing the isolated Python environment"
status info "Using $PYTHON; environment: $VENV_DIR"
if [[ ! -x "$VENV_DIR/bin/python" ]]; then
	"$PYTHON" -m venv "$VENV_DIR" || fail "Could not create the virtual environment. Install your distribution's Python venv/ensurepip package."
fi
"$VENV_DIR/bin/python" -m pip install --upgrade pip
"$VENV_DIR/bin/python" -m pip install "$ROOT_DIR"
status info "Checking Python package imports..."
"$VENV_DIR/bin/python" -c 'import sounddevice, vosk' || fail "Python dependencies failed their import check. See the pip error above."
status ok "Python environment and core dependencies are ready."

step "Checking the Vosk model"
if [[ -d "$MODEL_DIR" ]] && [[ ! -d "$MODEL_DIR/am" || ! -d "$MODEL_DIR/conf" ]]; then
	mv "$MODEL_DIR" "$MODEL_DIR.incomplete.$(date +%Y%m%d%H%M%S)"
	printf 'An incomplete model directory was preserved with an .incomplete suffix.\n'
fi
if [[ ! -d "$MODEL_DIR" ]]; then
	if [[ ! -s "$MODEL_ARCHIVE" ]]; then
		status info "Downloading the Vosk model archive (this may take a while)..."
		curl --fail --location --continue-at - --retry 5 --retry-delay 2 --connect-timeout 20 "$MODEL_URL" -o "$MODEL_ARCHIVE.part" || fail "Vosk model download failed. Check your internet connection and rerun the installer."
		mv "$MODEL_ARCHIVE.part" "$MODEL_ARCHIVE"
	fi

	status info "Verifying model archive checksum..."
	printf '%s  %s\n' "$MODEL_SHA256" "$MODEL_ARCHIVE" | sha256sum --check --status || {
		rm -f "$MODEL_ARCHIVE"
		fail "The model archive failed SHA-256 verification. The bad download was removed; rerun the installer."
	}
	status ok "Model archive checksum verified."
	status info "Extracting the Vosk model..."
	rm -rf "$TEMP_MODEL"
	mkdir -p "$TEMP_MODEL"
	unzip -q "$MODEL_ARCHIVE" -d "$TEMP_MODEL"
	[[ -d "$TEMP_MODEL/vosk-model-small-en-us-0.15" ]] || fail "The verified archive did not contain the expected Vosk model directory."
	mv "$TEMP_MODEL/vosk-model-small-en-us-0.15" "$MODEL_DIR"
	rm -rf "$TEMP_MODEL"
fi
[[ -d "$MODEL_DIR" ]] || fail "The Vosk model is not available after installation."
status ok "Vosk model is ready."

step "Initializing configuration"
if [[ ! -f "$CONFIG_DIR/config.json" ]]; then
	cp "$CONFIG_DIR/config.example.json" "$CONFIG_DIR/config.json"
	printf 'Created %s/config.json\n' "$CONFIG_DIR"
else
	status info "Preserving existing config/config.json"
fi

RECOGNITION_BACKEND="$("$VENV_DIR/bin/python" - "$CONFIG_DIR/config.json" <<'PY'
import json
import sys

try:
	with open(sys.argv[1], encoding="utf-8") as file:
		config = json.load(file)
except (OSError, json.JSONDecodeError):
	config = {}
print(config.get("recognition", {}).get("backend", "vosk"))
PY
)"
step "Checking optional speech-recognition backend"
if [[ "$RECOGNITION_BACKEND" == "sherpa" ]]; then
	status info "Sherpa-ONNX is selected in config; installing/verifying its optional runtime..."
	PYTHONPATH="$ROOT_DIR/src" "$VENV_DIR/bin/python" -m hukam.models install-sherpa || fail "Sherpa-ONNX could not be installed or its command-phrase preparation check failed. Fix the reported dependency or model issue, then rerun the installer."
	status ok "Sherpa-ONNX runtime and phrase preparation are ready."
else
	status skip "Sherpa-ONNX is not selected; leaving it uninstalled. Vosk remains active."
fi

step "Installing the hukam terminal command"
status info "Creating the hukam launcher in $USER_BIN..."
cat > "$LAUNCHER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$ROOT_DIR"
if [[ ! -x "\$ROOT_DIR/.venv/bin/python" ]]; then
	printf 'Hukam Python environment is missing. Run %s/install.sh to repair it.\\n' "\$ROOT_DIR" >&2
	exit 1
fi
export PYTHONPATH="\$ROOT_DIR/src\${PYTHONPATH:+:\$PYTHONPATH}"
exec "\$ROOT_DIR/.venv/bin/python" -m hukam.cli "\$@"
EOF
chmod 755 "$LAUNCHER"

status ok "Terminal command installed."
step "Installing Bash completion"
cat > "$BASH_COMPLETION_DIR/hukam" <<'COMPLETION'
_hukam_completion() {
	local current_word commands
	COMPREPLY=()
	current_word="${COMP_WORDS[COMP_CWORD]}"
	commands="start stop restart enable disable status logs run config repair doctor --version --help"
	if [[ "$COMP_CWORD" -eq 1 ]]; then
		COMPREPLY=( $(compgen -W "$commands" -- "$current_word") )
	fi
}
complete -F _hukam_completion hukam
COMPLETION
status ok "Bash completion installed."

step "Installing the user systemd service"
status info "Writing the user service and enabling it..."
cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Hukam local voice command listener
After=default.target

[Service]
Type=simple
WorkingDirectory=$ROOT_DIR
ExecStart=$LAUNCHER run
Restart=on-failure
RestartSec=3
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=default.target
EOF
systemctl --user daemon-reload
systemctl --user enable hukam.service
status ok "User service enabled."

step "Restarting Hukam with the installed version"
status info "Restarting the service..."
systemctl --user restart hukam.service || fail "Installation completed, but Hukam could not restart. Check the service log, fix the issue, then run 'hukam repair'."

status ok "Hukam service restarted."
step "Installation summary"
printf 'Hukam files: %s\n' "$ROOT_DIR"
printf 'Command: %s\n' "$LAUNCHER"
printf 'Config: %s/config.json\n' "$CONFIG_DIR"
printf 'Logs: %s\n' "$LOG_FILE"
if [[ ":$PATH:" != *":$USER_BIN:"* ]]; then
	printf '\nNOTE: %s is not currently in PATH. Add this to your shell profile:\n' "$USER_BIN"
	printf 'export PATH="$USER_BIN:$PATH"\n'
fi
if systemctl --user is-active --quiet hukam.service; then
	printf '\nHukam service is running with the installed version. Try: hukam status\n'
	if grep -Fq '"start typing"' "$CONFIG_DIR/config.json" && grep -Fq '"stop typing"' "$CONFIG_DIR/config.json"; then
		printf '\nQuick voice test (say either generic English phrase):\n'
		printf '  "Start typing"\n'
		printf '  "Stop typing"\n'
		printf 'Either phrase should produce a harmless confirmation in the service log.\n'
		printf 'Watch the result with: hukam logs\n'
	else
		printf '\nYour existing config was preserved. It does not currently contain the built-in demo phrases.\n'
		printf 'To try the demo, copy the test phrase entry from config/config.example.json into config/config.json, then wait for the automatic reload.\n'
	fi
	printf '\nBash completion is installed for new interactive Bash sessions.\n'
	printf 'If completion is unavailable, install the bash-completion package and start a new shell.\n'
else
	fail "The service did not remain active after restarting. Diagnose with: systemctl --user status hukam.service"
fi

step "Optional graphical control panel"
status info "Checking GTK4 availability and saved GUI preference..."
GUI_PYTHON="/usr/bin/python3"
GUI_AVAILABLE=false
if [[ -x "$GUI_PYTHON" ]] && "$GUI_PYTHON" -c 'import gi; gi.require_version("Gtk", "4.0"); from gi.repository import Gtk' >/dev/null 2>&1; then
	GUI_AVAILABLE=true
fi
GUI_STATE="$ROOT_DIR/.install-state"
GUI_CHOICE=""
if [[ "$GUI_OVERRIDE" != "auto" ]]; then
	GUI_CHOICE="$GUI_OVERRIDE"
elif [[ -f "$GUI_STATE" ]]; then
	GUI_CHOICE="$(sed -n 's/^gui=//p' "$GUI_STATE" | head -n 1)"
	[[ "$GUI_CHOICE" == "enabled" || "$GUI_CHOICE" == "disabled" ]] || GUI_CHOICE=""
fi
if [[ -z "$GUI_CHOICE" ]]; then
	if [[ "$GUI_AVAILABLE" == true && -t 0 ]]; then
		printf 'GTK4 support detected. The GUI is optional and uses the existing service.\n'
		read -r -p "Install the graphical control panel? [y/N] " answer
		case "$answer" in [yY]|[yY][eE][sS]) GUI_CHOICE="enabled" ;; *) GUI_CHOICE="disabled" ;; esac
	else
		GUI_CHOICE="disabled"
		if [[ "$GUI_AVAILABLE" != true ]]; then
			printf 'GTK4 bindings not detected; continuing with the CLI-only installation.\n'
			printf 'On Debian/Ubuntu, install python3-gi and gir1.2-gtk-4.0 to enable the GUI.\n'
		fi
	fi
fi
if [[ "$GUI_CHOICE" == "enabled" && "$GUI_AVAILABLE" != true ]]; then
	if [[ "$GUI_OVERRIDE" == "enabled" ]]; then
		fail "GUI requested but GTK4 bindings are unavailable for /usr/bin/python3. Install python3-gi and gir1.2-gtk-4.0, then rerun with --with-gui."
	fi
	printf "The saved GUI preference is enabled, but GTK4 is unavailable right now. Skipping GUI setup; the core service is unaffected.\\n"
fi
printf 'gui=%s\n' "$GUI_CHOICE" > "$GUI_STATE"
GUI_LAUNCHER="$USER_BIN/hukam-gui"
DATA_HOME="$HOME/.local/share"
if [[ -v XDG_DATA_HOME && -n "$XDG_DATA_HOME" ]]; then DATA_HOME="$XDG_DATA_HOME"; fi
DESKTOP_FILE="$DATA_HOME/applications/hukam.desktop"
ICON_FILE="$DATA_HOME/icons/hicolor/scalable/apps/hukam.svg"
if [[ "$GUI_CHOICE" == "enabled" && "$GUI_AVAILABLE" == true ]]; then
	mkdir -p "$(dirname -- "$DESKTOP_FILE")" "$(dirname -- "$ICON_FILE")"
	cat > "$GUI_LAUNCHER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
export HUKAM_ROOT="$ROOT_DIR"
exec "$GUI_PYTHON" "$ROOT_DIR/src/hukam/gui.py" "\$@"
EOF
	chmod 755 "$GUI_LAUNCHER"
	install -m 644 "$ROOT_DIR/data/icons/hukam.svg" "$ICON_FILE"
	cat > "$DESKTOP_FILE" <<EOF
[Desktop Entry]
Type=Application
Name=Hukam
Comment=Control your local voice commands
Exec="$GUI_LAUNCHER"
TryExec=$GUI_LAUNCHER
Icon=hukam
Terminal=false
Categories=Utility;Accessibility;
StartupNotify=true
EOF
	status ok "GTK control panel and desktop launcher installed."
elif [[ "$GUI_CHOICE" == "disabled" ]]; then
	rm -f "$GUI_LAUNCHER" "$DESKTOP_FILE" "$ICON_FILE"
	status skip "GUI not selected; the core service is fully functional."
else
	status warn "Keeping the existing GUI integration until GTK4 is available again."
fi
\033[31;1m'
	GREEN=

fail() {
	if [[ -t 2 && ! -v NO_COLOR ]]; then
		printf '\033[31;1m\nERROR:\033[0m %s\n' "$1" >&2
	else
		printf '\nERROR: %s\n' "$1" >&2
	fi
	printf 'Fix the issue and rerun: bash "%s/install.sh"\n' "$ROOT_DIR" >&2
	printf 'Installer log: %s\n' "$LOG_FILE" >&2
	exit 1
}

on_error() {
	local code=$?
	printf '\nERROR: installation stopped near line %s (exit %s).\n' "${BASH_LINENO[0]:-unknown}" "$code" >&2
	printf 'Completed steps and existing user data have been preserved. Rerun the installer to resume.\n' >&2
	printf 'Log: %s\n' "$LOG_FILE" >&2
	exit "$code"
}
trap on_error ERR

for tool in curl unzip sha256sum systemctl; do
	command -v "$tool" >/dev/null 2>&1 || fail "Required command '$tool' is missing. Install it with your Linux distribution's package manager."
done

PYTHON=""
for candidate in python3.13 python3.12 python3.11 python3.10; do
	if command -v "$candidate" >/dev/null 2>&1; then
		PYTHON="$candidate"
		break
	fi
done
[[ -n "$PYTHON" ]] || fail "Hukam currently requires Python 3.10–3.13. Python 3.14 is not supported by this dependency set yet."

step "Checking source directory"
[[ -f "$ROOT_DIR/pyproject.toml" && -d "$ROOT_DIR/src/hukam" ]] || fail "The source tree is incomplete. Run this installer from the cloned Hukam directory."
printf 'Hukam directory: %s\n' "$ROOT_DIR"

step "Creating or repairing the isolated Python environment"
if [[ ! -x "$VENV_DIR/bin/python" ]]; then
	"$PYTHON" -m venv "$VENV_DIR" || fail "Could not create the virtual environment. Install your distribution's Python venv/ensurepip package."
fi
"$VENV_DIR/bin/python" -m pip install --upgrade pip
"$VENV_DIR/bin/python" -m pip install "$ROOT_DIR"
"$VENV_DIR/bin/python" -c 'import sounddevice, vosk' || fail "Python dependencies failed their import check. See the pip error above."

step "Checking the Vosk model"
if [[ -d "$MODEL_DIR" ]] && [[ ! -d "$MODEL_DIR/am" || ! -d "$MODEL_DIR/conf" ]]; then
	mv "$MODEL_DIR" "$MODEL_DIR.incomplete.$(date +%Y%m%d%H%M%S)"
	printf 'An incomplete model directory was preserved with an .incomplete suffix.\n'
fi
if [[ ! -d "$MODEL_DIR" ]]; then
	if [[ ! -s "$MODEL_ARCHIVE" ]]; then
		curl --fail --location --continue-at - --retry 5 --retry-delay 2 --connect-timeout 20 "$MODEL_URL" -o "$MODEL_ARCHIVE.part" || fail "Vosk model download failed. Check your internet connection and rerun the installer."
		mv "$MODEL_ARCHIVE.part" "$MODEL_ARCHIVE"
	fi

	printf '%s  %s\n' "$MODEL_SHA256" "$MODEL_ARCHIVE" | sha256sum --check --status || {
		rm -f "$MODEL_ARCHIVE"
		fail "The model archive failed SHA-256 verification. The bad download was removed; rerun the installer."
	}
	rm -rf "$TEMP_MODEL"
	mkdir -p "$TEMP_MODEL"
	unzip -q "$MODEL_ARCHIVE" -d "$TEMP_MODEL"
	[[ -d "$TEMP_MODEL/vosk-model-small-en-us-0.15" ]] || fail "The verified archive did not contain the expected Vosk model directory."
	mv "$TEMP_MODEL/vosk-model-small-en-us-0.15" "$MODEL_DIR"
	rm -rf "$TEMP_MODEL"
fi
[[ -d "$MODEL_DIR" ]] || fail "The Vosk model is not available after installation."

step "Initializing configuration"
if [[ ! -f "$CONFIG_DIR/config.json" ]]; then
	cp "$CONFIG_DIR/config.example.json" "$CONFIG_DIR/config.json"
	printf 'Created %s/config.json\n' "$CONFIG_DIR"
else
	printf 'Preserving existing config/config.json\n'
fi

RECOGNITION_BACKEND="$("$VENV_DIR/bin/python" - "$CONFIG_DIR/config.json" <<'PY'
import json
import sys

try:
	with open(sys.argv[1], encoding="utf-8") as file:
		config = json.load(file)
except (OSError, json.JSONDecodeError):
	config = {}
print(config.get("recognition", {}).get("backend", "vosk"))
PY
)"
if [[ "$RECOGNITION_BACKEND" == "sherpa" ]]; then
	step "Installing and verifying the configured Sherpa-ONNX backend"
	PYTHONPATH="$ROOT_DIR/src" "$VENV_DIR/bin/python" -m hukam.models install-sherpa || fail "Sherpa-ONNX could not be installed or its command-phrase preparation check failed. Fix the reported dependency or model issue, then rerun the installer."
else
	printf '\nSherpa-ONNX is optional and was not installed; Vosk remains the active backend.\n'
fi

step "Installing the hukam terminal command"
cat > "$LAUNCHER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$ROOT_DIR"
if [[ ! -x "\$ROOT_DIR/.venv/bin/python" ]]; then
	printf 'Hukam Python environment is missing. Run %s/install.sh to repair it.\\n' "\$ROOT_DIR" >&2
	exit 1
fi
export PYTHONPATH="\$ROOT_DIR/src\${PYTHONPATH:+:\$PYTHONPATH}"
exec "\$ROOT_DIR/.venv/bin/python" -m hukam.cli "\$@"
EOF
chmod 755 "$LAUNCHER"

step "Installing Bash completion"
cat > "$BASH_COMPLETION_DIR/hukam" <<'COMPLETION'
_hukam_completion() {
	local current_word commands
	COMPREPLY=()
	current_word="${COMP_WORDS[COMP_CWORD]}"
	commands="start stop restart enable disable status logs run config repair doctor --version --help"
	if [[ "$COMP_CWORD" -eq 1 ]]; then
		COMPREPLY=( $(compgen -W "$commands" -- "$current_word") )
	fi
}
complete -F _hukam_completion hukam
COMPLETION
printf 'Installed Bash completion: %s/hukam\n' "$BASH_COMPLETION_DIR"

step "Installing the user systemd service"
cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Hukam local voice command listener
After=default.target

[Service]
Type=simple
WorkingDirectory=$ROOT_DIR
ExecStart=$LAUNCHER run
Restart=on-failure
RestartSec=3
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=default.target
EOF
systemctl --user daemon-reload
systemctl --user enable hukam.service

step "Restarting Hukam with the installed version"
systemctl --user restart hukam.service || fail "Installation completed, but Hukam could not restart. Check the service log, fix the issue, then run 'hukam repair'."

step "Installation summary"
printf 'Hukam files: %s\n' "$ROOT_DIR"
printf 'Command: %s\n' "$LAUNCHER"
printf 'Config: %s/config.json\n' "$CONFIG_DIR"
printf 'Logs: %s\n' "$LOG_FILE"
if [[ ":$PATH:" != *":$USER_BIN:"* ]]; then
	printf '\nNOTE: %s is not currently in PATH. Add this to your shell profile:\n' "$USER_BIN"
	printf 'export PATH="$USER_BIN:$PATH"\n'
fi
if systemctl --user is-active --quiet hukam.service; then
	printf '\nHukam service is running with the installed version. Try: hukam status\n'
	if grep -Fq '"start typing"' "$CONFIG_DIR/config.json" && grep -Fq '"stop typing"' "$CONFIG_DIR/config.json"; then
		printf '\nQuick voice test (say either generic English phrase):\n'
		printf '  "Start typing"\n'
		printf '  "Stop typing"\n'
		printf 'Either phrase should produce a harmless confirmation in the service log.\n'
		printf 'Watch the result with: hukam logs\n'
	else
		printf '\nYour existing config was preserved. It does not currently contain the built-in demo phrases.\n'
		printf 'To try the demo, copy the test phrase entry from config/config.example.json into config/config.json, then wait for the automatic reload.\n'
	fi
	printf '\nBash completion is installed for new interactive Bash sessions.\n'
	printf 'If completion is unavailable, install the bash-completion package and start a new shell.\n'
else
	fail "The service did not remain active after restarting. Diagnose with: systemctl --user status hukam.service"
fi

step "Optional graphical control panel"
GUI_PYTHON="/usr/bin/python3"
GUI_AVAILABLE=false
if [[ -x "$GUI_PYTHON" ]] && "$GUI_PYTHON" -c 'import gi; gi.require_version("Gtk", "4.0"); from gi.repository import Gtk' >/dev/null 2>&1; then
	GUI_AVAILABLE=true
fi
GUI_STATE="$ROOT_DIR/.install-state"
GUI_CHOICE=""
if [[ "$GUI_OVERRIDE" != "auto" ]]; then
	GUI_CHOICE="$GUI_OVERRIDE"
elif [[ -f "$GUI_STATE" ]]; then
	GUI_CHOICE="$(sed -n 's/^gui=//p' "$GUI_STATE" | head -n 1)"
	[[ "$GUI_CHOICE" == "enabled" || "$GUI_CHOICE" == "disabled" ]] || GUI_CHOICE=""
fi
if [[ -z "$GUI_CHOICE" ]]; then
	if [[ "$GUI_AVAILABLE" == true && -t 0 ]]; then
		printf 'GTK4 support detected. The GUI is optional and uses the existing service.\n'
		read -r -p "Install the graphical control panel? [y/N] " answer
		case "$answer" in [yY]|[yY][eE][sS]) GUI_CHOICE="enabled" ;; *) GUI_CHOICE="disabled" ;; esac
	else
		GUI_CHOICE="disabled"
		if [[ "$GUI_AVAILABLE" != true ]]; then
			printf 'GTK4 bindings not detected; continuing with the CLI-only installation.\n'
			printf 'On Debian/Ubuntu, install python3-gi and gir1.2-gtk-4.0 to enable the GUI.\n'
		fi
	fi
fi
if [[ "$GUI_CHOICE" == "enabled" && "$GUI_AVAILABLE" != true ]]; then
	if [[ "$GUI_OVERRIDE" == "enabled" ]]; then
		fail "GUI requested but GTK4 bindings are unavailable for /usr/bin/python3. Install python3-gi and gir1.2-gtk-4.0, then rerun with --with-gui."
	fi
	printf "The saved GUI preference is enabled, but GTK4 is unavailable right now. Skipping GUI setup; the core service is unaffected.\\n"
fi
printf 'gui=%s\n' "$GUI_CHOICE" > "$GUI_STATE"
GUI_LAUNCHER="$USER_BIN/hukam-gui"
DATA_HOME="$HOME/.local/share"
if [[ -v XDG_DATA_HOME && -n "$XDG_DATA_HOME" ]]; then DATA_HOME="$XDG_DATA_HOME"; fi
DESKTOP_FILE="$DATA_HOME/applications/hukam.desktop"
ICON_FILE="$DATA_HOME/icons/hicolor/scalable/apps/hukam.svg"
if [[ "$GUI_CHOICE" == "enabled" && "$GUI_AVAILABLE" == true ]]; then
	mkdir -p "$(dirname -- "$DESKTOP_FILE")" "$(dirname -- "$ICON_FILE")"
	cat > "$GUI_LAUNCHER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
export HUKAM_ROOT="$ROOT_DIR"
exec "$GUI_PYTHON" "$ROOT_DIR/src/hukam/gui.py" "\$@"
EOF
	chmod 755 "$GUI_LAUNCHER"
	install -m 644 "$ROOT_DIR/data/icons/hukam.svg" "$ICON_FILE"
	cat > "$DESKTOP_FILE" <<EOF
[Desktop Entry]
Type=Application
Name=Hukam
Comment=Control your local voice commands
Exec="$GUI_LAUNCHER"
TryExec=$GUI_LAUNCHER
Icon=hukam
Terminal=false
Categories=Utility;Accessibility;
StartupNotify=true
EOF
	printf 'Installed optional GTK control panel, application launcher, and icon.\n'
elif [[ "$GUI_CHOICE" == "disabled" ]]; then
	rm -f "$GUI_LAUNCHER" "$DESKTOP_FILE" "$ICON_FILE"
	printf 'GUI not selected; core service remains fully functional.\\n'
else
	printf 'Keeping the existing GUI integration until GTK4 is available again.\\n'
fi
\033[32;1m'
	YELLOW=

fail() {
	if [[ -t 2 && ! -v NO_COLOR ]]; then
		printf '\033[31;1m\nERROR:\033[0m %s\n' "$1" >&2
	else
		printf '\nERROR: %s\n' "$1" >&2
	fi
	printf 'Fix the issue and rerun: bash "%s/install.sh"\n' "$ROOT_DIR" >&2
	printf 'Installer log: %s\n' "$LOG_FILE" >&2
	exit 1
}

on_error() {
	local code=$?
	printf '\nERROR: installation stopped near line %s (exit %s).\n' "${BASH_LINENO[0]:-unknown}" "$code" >&2
	printf 'Completed steps and existing user data have been preserved. Rerun the installer to resume.\n' >&2
	printf 'Log: %s\n' "$LOG_FILE" >&2
	exit "$code"
}
trap on_error ERR

for tool in curl unzip sha256sum systemctl; do
	command -v "$tool" >/dev/null 2>&1 || fail "Required command '$tool' is missing. Install it with your Linux distribution's package manager."
done

PYTHON=""
for candidate in python3.13 python3.12 python3.11 python3.10; do
	if command -v "$candidate" >/dev/null 2>&1; then
		PYTHON="$candidate"
		break
	fi
done
[[ -n "$PYTHON" ]] || fail "Hukam currently requires Python 3.10–3.13. Python 3.14 is not supported by this dependency set yet."

step "Checking source directory"
[[ -f "$ROOT_DIR/pyproject.toml" && -d "$ROOT_DIR/src/hukam" ]] || fail "The source tree is incomplete. Run this installer from the cloned Hukam directory."
printf 'Hukam directory: %s\n' "$ROOT_DIR"

step "Creating or repairing the isolated Python environment"
if [[ ! -x "$VENV_DIR/bin/python" ]]; then
	"$PYTHON" -m venv "$VENV_DIR" || fail "Could not create the virtual environment. Install your distribution's Python venv/ensurepip package."
fi
"$VENV_DIR/bin/python" -m pip install --upgrade pip
"$VENV_DIR/bin/python" -m pip install "$ROOT_DIR"
"$VENV_DIR/bin/python" -c 'import sounddevice, vosk' || fail "Python dependencies failed their import check. See the pip error above."

step "Checking the Vosk model"
if [[ -d "$MODEL_DIR" ]] && [[ ! -d "$MODEL_DIR/am" || ! -d "$MODEL_DIR/conf" ]]; then
	mv "$MODEL_DIR" "$MODEL_DIR.incomplete.$(date +%Y%m%d%H%M%S)"
	printf 'An incomplete model directory was preserved with an .incomplete suffix.\n'
fi
if [[ ! -d "$MODEL_DIR" ]]; then
	if [[ ! -s "$MODEL_ARCHIVE" ]]; then
		curl --fail --location --continue-at - --retry 5 --retry-delay 2 --connect-timeout 20 "$MODEL_URL" -o "$MODEL_ARCHIVE.part" || fail "Vosk model download failed. Check your internet connection and rerun the installer."
		mv "$MODEL_ARCHIVE.part" "$MODEL_ARCHIVE"
	fi

	printf '%s  %s\n' "$MODEL_SHA256" "$MODEL_ARCHIVE" | sha256sum --check --status || {
		rm -f "$MODEL_ARCHIVE"
		fail "The model archive failed SHA-256 verification. The bad download was removed; rerun the installer."
	}
	rm -rf "$TEMP_MODEL"
	mkdir -p "$TEMP_MODEL"
	unzip -q "$MODEL_ARCHIVE" -d "$TEMP_MODEL"
	[[ -d "$TEMP_MODEL/vosk-model-small-en-us-0.15" ]] || fail "The verified archive did not contain the expected Vosk model directory."
	mv "$TEMP_MODEL/vosk-model-small-en-us-0.15" "$MODEL_DIR"
	rm -rf "$TEMP_MODEL"
fi
[[ -d "$MODEL_DIR" ]] || fail "The Vosk model is not available after installation."

step "Initializing configuration"
if [[ ! -f "$CONFIG_DIR/config.json" ]]; then
	cp "$CONFIG_DIR/config.example.json" "$CONFIG_DIR/config.json"
	printf 'Created %s/config.json\n' "$CONFIG_DIR"
else
	printf 'Preserving existing config/config.json\n'
fi

RECOGNITION_BACKEND="$("$VENV_DIR/bin/python" - "$CONFIG_DIR/config.json" <<'PY'
import json
import sys

try:
	with open(sys.argv[1], encoding="utf-8") as file:
		config = json.load(file)
except (OSError, json.JSONDecodeError):
	config = {}
print(config.get("recognition", {}).get("backend", "vosk"))
PY
)"
if [[ "$RECOGNITION_BACKEND" == "sherpa" ]]; then
	step "Installing and verifying the configured Sherpa-ONNX backend"
	PYTHONPATH="$ROOT_DIR/src" "$VENV_DIR/bin/python" -m hukam.models install-sherpa || fail "Sherpa-ONNX could not be installed or its command-phrase preparation check failed. Fix the reported dependency or model issue, then rerun the installer."
else
	printf '\nSherpa-ONNX is optional and was not installed; Vosk remains the active backend.\n'
fi

step "Installing the hukam terminal command"
cat > "$LAUNCHER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$ROOT_DIR"
if [[ ! -x "\$ROOT_DIR/.venv/bin/python" ]]; then
	printf 'Hukam Python environment is missing. Run %s/install.sh to repair it.\\n' "\$ROOT_DIR" >&2
	exit 1
fi
export PYTHONPATH="\$ROOT_DIR/src\${PYTHONPATH:+:\$PYTHONPATH}"
exec "\$ROOT_DIR/.venv/bin/python" -m hukam.cli "\$@"
EOF
chmod 755 "$LAUNCHER"

step "Installing Bash completion"
cat > "$BASH_COMPLETION_DIR/hukam" <<'COMPLETION'
_hukam_completion() {
	local current_word commands
	COMPREPLY=()
	current_word="${COMP_WORDS[COMP_CWORD]}"
	commands="start stop restart enable disable status logs run config repair doctor --version --help"
	if [[ "$COMP_CWORD" -eq 1 ]]; then
		COMPREPLY=( $(compgen -W "$commands" -- "$current_word") )
	fi
}
complete -F _hukam_completion hukam
COMPLETION
printf 'Installed Bash completion: %s/hukam\n' "$BASH_COMPLETION_DIR"

step "Installing the user systemd service"
cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Hukam local voice command listener
After=default.target

[Service]
Type=simple
WorkingDirectory=$ROOT_DIR
ExecStart=$LAUNCHER run
Restart=on-failure
RestartSec=3
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=default.target
EOF
systemctl --user daemon-reload
systemctl --user enable hukam.service

step "Restarting Hukam with the installed version"
systemctl --user restart hukam.service || fail "Installation completed, but Hukam could not restart. Check the service log, fix the issue, then run 'hukam repair'."

step "Installation summary"
printf 'Hukam files: %s\n' "$ROOT_DIR"
printf 'Command: %s\n' "$LAUNCHER"
printf 'Config: %s/config.json\n' "$CONFIG_DIR"
printf 'Logs: %s\n' "$LOG_FILE"
if [[ ":$PATH:" != *":$USER_BIN:"* ]]; then
	printf '\nNOTE: %s is not currently in PATH. Add this to your shell profile:\n' "$USER_BIN"
	printf 'export PATH="$USER_BIN:$PATH"\n'
fi
if systemctl --user is-active --quiet hukam.service; then
	printf '\nHukam service is running with the installed version. Try: hukam status\n'
	if grep -Fq '"start typing"' "$CONFIG_DIR/config.json" && grep -Fq '"stop typing"' "$CONFIG_DIR/config.json"; then
		printf '\nQuick voice test (say either generic English phrase):\n'
		printf '  "Start typing"\n'
		printf '  "Stop typing"\n'
		printf 'Either phrase should produce a harmless confirmation in the service log.\n'
		printf 'Watch the result with: hukam logs\n'
	else
		printf '\nYour existing config was preserved. It does not currently contain the built-in demo phrases.\n'
		printf 'To try the demo, copy the test phrase entry from config/config.example.json into config/config.json, then wait for the automatic reload.\n'
	fi
	printf '\nBash completion is installed for new interactive Bash sessions.\n'
	printf 'If completion is unavailable, install the bash-completion package and start a new shell.\n'
else
	fail "The service did not remain active after restarting. Diagnose with: systemctl --user status hukam.service"
fi

step "Optional graphical control panel"
GUI_PYTHON="/usr/bin/python3"
GUI_AVAILABLE=false
if [[ -x "$GUI_PYTHON" ]] && "$GUI_PYTHON" -c 'import gi; gi.require_version("Gtk", "4.0"); from gi.repository import Gtk' >/dev/null 2>&1; then
	GUI_AVAILABLE=true
fi
GUI_STATE="$ROOT_DIR/.install-state"
GUI_CHOICE=""
if [[ "$GUI_OVERRIDE" != "auto" ]]; then
	GUI_CHOICE="$GUI_OVERRIDE"
elif [[ -f "$GUI_STATE" ]]; then
	GUI_CHOICE="$(sed -n 's/^gui=//p' "$GUI_STATE" | head -n 1)"
	[[ "$GUI_CHOICE" == "enabled" || "$GUI_CHOICE" == "disabled" ]] || GUI_CHOICE=""
fi
if [[ -z "$GUI_CHOICE" ]]; then
	if [[ "$GUI_AVAILABLE" == true && -t 0 ]]; then
		printf 'GTK4 support detected. The GUI is optional and uses the existing service.\n'
		read -r -p "Install the graphical control panel? [y/N] " answer
		case "$answer" in [yY]|[yY][eE][sS]) GUI_CHOICE="enabled" ;; *) GUI_CHOICE="disabled" ;; esac
	else
		GUI_CHOICE="disabled"
		if [[ "$GUI_AVAILABLE" != true ]]; then
			printf 'GTK4 bindings not detected; continuing with the CLI-only installation.\n'
			printf 'On Debian/Ubuntu, install python3-gi and gir1.2-gtk-4.0 to enable the GUI.\n'
		fi
	fi
fi
if [[ "$GUI_CHOICE" == "enabled" && "$GUI_AVAILABLE" != true ]]; then
	if [[ "$GUI_OVERRIDE" == "enabled" ]]; then
		fail "GUI requested but GTK4 bindings are unavailable for /usr/bin/python3. Install python3-gi and gir1.2-gtk-4.0, then rerun with --with-gui."
	fi
	printf "The saved GUI preference is enabled, but GTK4 is unavailable right now. Skipping GUI setup; the core service is unaffected.\\n"
fi
printf 'gui=%s\n' "$GUI_CHOICE" > "$GUI_STATE"
GUI_LAUNCHER="$USER_BIN/hukam-gui"
DATA_HOME="$HOME/.local/share"
if [[ -v XDG_DATA_HOME && -n "$XDG_DATA_HOME" ]]; then DATA_HOME="$XDG_DATA_HOME"; fi
DESKTOP_FILE="$DATA_HOME/applications/hukam.desktop"
ICON_FILE="$DATA_HOME/icons/hicolor/scalable/apps/hukam.svg"
if [[ "$GUI_CHOICE" == "enabled" && "$GUI_AVAILABLE" == true ]]; then
	mkdir -p "$(dirname -- "$DESKTOP_FILE")" "$(dirname -- "$ICON_FILE")"
	cat > "$GUI_LAUNCHER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
export HUKAM_ROOT="$ROOT_DIR"
exec "$GUI_PYTHON" "$ROOT_DIR/src/hukam/gui.py" "\$@"
EOF
	chmod 755 "$GUI_LAUNCHER"
	install -m 644 "$ROOT_DIR/data/icons/hukam.svg" "$ICON_FILE"
	cat > "$DESKTOP_FILE" <<EOF
[Desktop Entry]
Type=Application
Name=Hukam
Comment=Control your local voice commands
Exec="$GUI_LAUNCHER"
TryExec=$GUI_LAUNCHER
Icon=hukam
Terminal=false
Categories=Utility;Accessibility;
StartupNotify=true
EOF
	printf 'Installed optional GTK control panel, application launcher, and icon.\n'
elif [[ "$GUI_CHOICE" == "disabled" ]]; then
	rm -f "$GUI_LAUNCHER" "$DESKTOP_FILE" "$ICON_FILE"
	printf 'GUI not selected; core service remains fully functional.\\n'
else
	printf 'Keeping the existing GUI integration until GTK4 is available again.\\n'
fi
\033[33;1m'
	BLUE=

fail() {
	if [[ -t 2 && ! -v NO_COLOR ]]; then
		printf '\033[31;1m\nERROR:\033[0m %s\n' "$1" >&2
	else
		printf '\nERROR: %s\n' "$1" >&2
	fi
	printf 'Fix the issue and rerun: bash "%s/install.sh"\n' "$ROOT_DIR" >&2
	printf 'Installer log: %s\n' "$LOG_FILE" >&2
	exit 1
}

on_error() {
	local code=$?
	printf '\nERROR: installation stopped near line %s (exit %s).\n' "${BASH_LINENO[0]:-unknown}" "$code" >&2
	printf 'Completed steps and existing user data have been preserved. Rerun the installer to resume.\n' >&2
	printf 'Log: %s\n' "$LOG_FILE" >&2
	exit "$code"
}
trap on_error ERR

for tool in curl unzip sha256sum systemctl; do
	command -v "$tool" >/dev/null 2>&1 || fail "Required command '$tool' is missing. Install it with your Linux distribution's package manager."
done

PYTHON=""
for candidate in python3.13 python3.12 python3.11 python3.10; do
	if command -v "$candidate" >/dev/null 2>&1; then
		PYTHON="$candidate"
		break
	fi
done
[[ -n "$PYTHON" ]] || fail "Hukam currently requires Python 3.10–3.13. Python 3.14 is not supported by this dependency set yet."

step "Checking source directory"
[[ -f "$ROOT_DIR/pyproject.toml" && -d "$ROOT_DIR/src/hukam" ]] || fail "The source tree is incomplete. Run this installer from the cloned Hukam directory."
printf 'Hukam directory: %s\n' "$ROOT_DIR"

step "Creating or repairing the isolated Python environment"
if [[ ! -x "$VENV_DIR/bin/python" ]]; then
	"$PYTHON" -m venv "$VENV_DIR" || fail "Could not create the virtual environment. Install your distribution's Python venv/ensurepip package."
fi
"$VENV_DIR/bin/python" -m pip install --upgrade pip
"$VENV_DIR/bin/python" -m pip install "$ROOT_DIR"
"$VENV_DIR/bin/python" -c 'import sounddevice, vosk' || fail "Python dependencies failed their import check. See the pip error above."

step "Checking the Vosk model"
if [[ -d "$MODEL_DIR" ]] && [[ ! -d "$MODEL_DIR/am" || ! -d "$MODEL_DIR/conf" ]]; then
	mv "$MODEL_DIR" "$MODEL_DIR.incomplete.$(date +%Y%m%d%H%M%S)"
	printf 'An incomplete model directory was preserved with an .incomplete suffix.\n'
fi
if [[ ! -d "$MODEL_DIR" ]]; then
	if [[ ! -s "$MODEL_ARCHIVE" ]]; then
		curl --fail --location --continue-at - --retry 5 --retry-delay 2 --connect-timeout 20 "$MODEL_URL" -o "$MODEL_ARCHIVE.part" || fail "Vosk model download failed. Check your internet connection and rerun the installer."
		mv "$MODEL_ARCHIVE.part" "$MODEL_ARCHIVE"
	fi

	printf '%s  %s\n' "$MODEL_SHA256" "$MODEL_ARCHIVE" | sha256sum --check --status || {
		rm -f "$MODEL_ARCHIVE"
		fail "The model archive failed SHA-256 verification. The bad download was removed; rerun the installer."
	}
	rm -rf "$TEMP_MODEL"
	mkdir -p "$TEMP_MODEL"
	unzip -q "$MODEL_ARCHIVE" -d "$TEMP_MODEL"
	[[ -d "$TEMP_MODEL/vosk-model-small-en-us-0.15" ]] || fail "The verified archive did not contain the expected Vosk model directory."
	mv "$TEMP_MODEL/vosk-model-small-en-us-0.15" "$MODEL_DIR"
	rm -rf "$TEMP_MODEL"
fi
[[ -d "$MODEL_DIR" ]] || fail "The Vosk model is not available after installation."

step "Initializing configuration"
if [[ ! -f "$CONFIG_DIR/config.json" ]]; then
	cp "$CONFIG_DIR/config.example.json" "$CONFIG_DIR/config.json"
	printf 'Created %s/config.json\n' "$CONFIG_DIR"
else
	printf 'Preserving existing config/config.json\n'
fi

RECOGNITION_BACKEND="$("$VENV_DIR/bin/python" - "$CONFIG_DIR/config.json" <<'PY'
import json
import sys

try:
	with open(sys.argv[1], encoding="utf-8") as file:
		config = json.load(file)
except (OSError, json.JSONDecodeError):
	config = {}
print(config.get("recognition", {}).get("backend", "vosk"))
PY
)"
if [[ "$RECOGNITION_BACKEND" == "sherpa" ]]; then
	step "Installing and verifying the configured Sherpa-ONNX backend"
	PYTHONPATH="$ROOT_DIR/src" "$VENV_DIR/bin/python" -m hukam.models install-sherpa || fail "Sherpa-ONNX could not be installed or its command-phrase preparation check failed. Fix the reported dependency or model issue, then rerun the installer."
else
	printf '\nSherpa-ONNX is optional and was not installed; Vosk remains the active backend.\n'
fi

step "Installing the hukam terminal command"
cat > "$LAUNCHER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$ROOT_DIR"
if [[ ! -x "\$ROOT_DIR/.venv/bin/python" ]]; then
	printf 'Hukam Python environment is missing. Run %s/install.sh to repair it.\\n' "\$ROOT_DIR" >&2
	exit 1
fi
export PYTHONPATH="\$ROOT_DIR/src\${PYTHONPATH:+:\$PYTHONPATH}"
exec "\$ROOT_DIR/.venv/bin/python" -m hukam.cli "\$@"
EOF
chmod 755 "$LAUNCHER"

step "Installing Bash completion"
cat > "$BASH_COMPLETION_DIR/hukam" <<'COMPLETION'
_hukam_completion() {
	local current_word commands
	COMPREPLY=()
	current_word="${COMP_WORDS[COMP_CWORD]}"
	commands="start stop restart enable disable status logs run config repair doctor --version --help"
	if [[ "$COMP_CWORD" -eq 1 ]]; then
		COMPREPLY=( $(compgen -W "$commands" -- "$current_word") )
	fi
}
complete -F _hukam_completion hukam
COMPLETION
printf 'Installed Bash completion: %s/hukam\n' "$BASH_COMPLETION_DIR"

step "Installing the user systemd service"
cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Hukam local voice command listener
After=default.target

[Service]
Type=simple
WorkingDirectory=$ROOT_DIR
ExecStart=$LAUNCHER run
Restart=on-failure
RestartSec=3
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=default.target
EOF
systemctl --user daemon-reload
systemctl --user enable hukam.service

step "Restarting Hukam with the installed version"
systemctl --user restart hukam.service || fail "Installation completed, but Hukam could not restart. Check the service log, fix the issue, then run 'hukam repair'."

step "Installation summary"
printf 'Hukam files: %s\n' "$ROOT_DIR"
printf 'Command: %s\n' "$LAUNCHER"
printf 'Config: %s/config.json\n' "$CONFIG_DIR"
printf 'Logs: %s\n' "$LOG_FILE"
if [[ ":$PATH:" != *":$USER_BIN:"* ]]; then
	printf '\nNOTE: %s is not currently in PATH. Add this to your shell profile:\n' "$USER_BIN"
	printf 'export PATH="$USER_BIN:$PATH"\n'
fi
if systemctl --user is-active --quiet hukam.service; then
	printf '\nHukam service is running with the installed version. Try: hukam status\n'
	if grep -Fq '"start typing"' "$CONFIG_DIR/config.json" && grep -Fq '"stop typing"' "$CONFIG_DIR/config.json"; then
		printf '\nQuick voice test (say either generic English phrase):\n'
		printf '  "Start typing"\n'
		printf '  "Stop typing"\n'
		printf 'Either phrase should produce a harmless confirmation in the service log.\n'
		printf 'Watch the result with: hukam logs\n'
	else
		printf '\nYour existing config was preserved. It does not currently contain the built-in demo phrases.\n'
		printf 'To try the demo, copy the test phrase entry from config/config.example.json into config/config.json, then wait for the automatic reload.\n'
	fi
	printf '\nBash completion is installed for new interactive Bash sessions.\n'
	printf 'If completion is unavailable, install the bash-completion package and start a new shell.\n'
else
	fail "The service did not remain active after restarting. Diagnose with: systemctl --user status hukam.service"
fi

step "Optional graphical control panel"
GUI_PYTHON="/usr/bin/python3"
GUI_AVAILABLE=false
if [[ -x "$GUI_PYTHON" ]] && "$GUI_PYTHON" -c 'import gi; gi.require_version("Gtk", "4.0"); from gi.repository import Gtk' >/dev/null 2>&1; then
	GUI_AVAILABLE=true
fi
GUI_STATE="$ROOT_DIR/.install-state"
GUI_CHOICE=""
if [[ "$GUI_OVERRIDE" != "auto" ]]; then
	GUI_CHOICE="$GUI_OVERRIDE"
elif [[ -f "$GUI_STATE" ]]; then
	GUI_CHOICE="$(sed -n 's/^gui=//p' "$GUI_STATE" | head -n 1)"
	[[ "$GUI_CHOICE" == "enabled" || "$GUI_CHOICE" == "disabled" ]] || GUI_CHOICE=""
fi
if [[ -z "$GUI_CHOICE" ]]; then
	if [[ "$GUI_AVAILABLE" == true && -t 0 ]]; then
		printf 'GTK4 support detected. The GUI is optional and uses the existing service.\n'
		read -r -p "Install the graphical control panel? [y/N] " answer
		case "$answer" in [yY]|[yY][eE][sS]) GUI_CHOICE="enabled" ;; *) GUI_CHOICE="disabled" ;; esac
	else
		GUI_CHOICE="disabled"
		if [[ "$GUI_AVAILABLE" != true ]]; then
			printf 'GTK4 bindings not detected; continuing with the CLI-only installation.\n'
			printf 'On Debian/Ubuntu, install python3-gi and gir1.2-gtk-4.0 to enable the GUI.\n'
		fi
	fi
fi
if [[ "$GUI_CHOICE" == "enabled" && "$GUI_AVAILABLE" != true ]]; then
	if [[ "$GUI_OVERRIDE" == "enabled" ]]; then
		fail "GUI requested but GTK4 bindings are unavailable for /usr/bin/python3. Install python3-gi and gir1.2-gtk-4.0, then rerun with --with-gui."
	fi
	printf "The saved GUI preference is enabled, but GTK4 is unavailable right now. Skipping GUI setup; the core service is unaffected.\\n"
fi
printf 'gui=%s\n' "$GUI_CHOICE" > "$GUI_STATE"
GUI_LAUNCHER="$USER_BIN/hukam-gui"
DATA_HOME="$HOME/.local/share"
if [[ -v XDG_DATA_HOME && -n "$XDG_DATA_HOME" ]]; then DATA_HOME="$XDG_DATA_HOME"; fi
DESKTOP_FILE="$DATA_HOME/applications/hukam.desktop"
ICON_FILE="$DATA_HOME/icons/hicolor/scalable/apps/hukam.svg"
if [[ "$GUI_CHOICE" == "enabled" && "$GUI_AVAILABLE" == true ]]; then
	mkdir -p "$(dirname -- "$DESKTOP_FILE")" "$(dirname -- "$ICON_FILE")"
	cat > "$GUI_LAUNCHER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
export HUKAM_ROOT="$ROOT_DIR"
exec "$GUI_PYTHON" "$ROOT_DIR/src/hukam/gui.py" "\$@"
EOF
	chmod 755 "$GUI_LAUNCHER"
	install -m 644 "$ROOT_DIR/data/icons/hukam.svg" "$ICON_FILE"
	cat > "$DESKTOP_FILE" <<EOF
[Desktop Entry]
Type=Application
Name=Hukam
Comment=Control your local voice commands
Exec="$GUI_LAUNCHER"
TryExec=$GUI_LAUNCHER
Icon=hukam
Terminal=false
Categories=Utility;Accessibility;
StartupNotify=true
EOF
	printf 'Installed optional GTK control panel, application launcher, and icon.\n'
elif [[ "$GUI_CHOICE" == "disabled" ]]; then
	rm -f "$GUI_LAUNCHER" "$DESKTOP_FILE" "$ICON_FILE"
	printf 'GUI not selected; core service remains fully functional.\\n'
else
	printf 'Keeping the existing GUI integration until GTK4 is available again.\\n'
fi
\033[34;1m'
	CYAN=

fail() {
	if [[ -t 2 && ! -v NO_COLOR ]]; then
		printf '\033[31;1m\nERROR:\033[0m %s\n' "$1" >&2
	else
		printf '\nERROR: %s\n' "$1" >&2
	fi
	printf 'Fix the issue and rerun: bash "%s/install.sh"\n' "$ROOT_DIR" >&2
	printf 'Installer log: %s\n' "$LOG_FILE" >&2
	exit 1
}

on_error() {
	local code=$?
	printf '\nERROR: installation stopped near line %s (exit %s).\n' "${BASH_LINENO[0]:-unknown}" "$code" >&2
	printf 'Completed steps and existing user data have been preserved. Rerun the installer to resume.\n' >&2
	printf 'Log: %s\n' "$LOG_FILE" >&2
	exit "$code"
}
trap on_error ERR

for tool in curl unzip sha256sum systemctl; do
	command -v "$tool" >/dev/null 2>&1 || fail "Required command '$tool' is missing. Install it with your Linux distribution's package manager."
done

PYTHON=""
for candidate in python3.13 python3.12 python3.11 python3.10; do
	if command -v "$candidate" >/dev/null 2>&1; then
		PYTHON="$candidate"
		break
	fi
done
[[ -n "$PYTHON" ]] || fail "Hukam currently requires Python 3.10–3.13. Python 3.14 is not supported by this dependency set yet."

step "Checking source directory"
[[ -f "$ROOT_DIR/pyproject.toml" && -d "$ROOT_DIR/src/hukam" ]] || fail "The source tree is incomplete. Run this installer from the cloned Hukam directory."
printf 'Hukam directory: %s\n' "$ROOT_DIR"

step "Creating or repairing the isolated Python environment"
if [[ ! -x "$VENV_DIR/bin/python" ]]; then
	"$PYTHON" -m venv "$VENV_DIR" || fail "Could not create the virtual environment. Install your distribution's Python venv/ensurepip package."
fi
"$VENV_DIR/bin/python" -m pip install --upgrade pip
"$VENV_DIR/bin/python" -m pip install "$ROOT_DIR"
"$VENV_DIR/bin/python" -c 'import sounddevice, vosk' || fail "Python dependencies failed their import check. See the pip error above."

step "Checking the Vosk model"
if [[ -d "$MODEL_DIR" ]] && [[ ! -d "$MODEL_DIR/am" || ! -d "$MODEL_DIR/conf" ]]; then
	mv "$MODEL_DIR" "$MODEL_DIR.incomplete.$(date +%Y%m%d%H%M%S)"
	printf 'An incomplete model directory was preserved with an .incomplete suffix.\n'
fi
if [[ ! -d "$MODEL_DIR" ]]; then
	if [[ ! -s "$MODEL_ARCHIVE" ]]; then
		curl --fail --location --continue-at - --retry 5 --retry-delay 2 --connect-timeout 20 "$MODEL_URL" -o "$MODEL_ARCHIVE.part" || fail "Vosk model download failed. Check your internet connection and rerun the installer."
		mv "$MODEL_ARCHIVE.part" "$MODEL_ARCHIVE"
	fi

	printf '%s  %s\n' "$MODEL_SHA256" "$MODEL_ARCHIVE" | sha256sum --check --status || {
		rm -f "$MODEL_ARCHIVE"
		fail "The model archive failed SHA-256 verification. The bad download was removed; rerun the installer."
	}
	rm -rf "$TEMP_MODEL"
	mkdir -p "$TEMP_MODEL"
	unzip -q "$MODEL_ARCHIVE" -d "$TEMP_MODEL"
	[[ -d "$TEMP_MODEL/vosk-model-small-en-us-0.15" ]] || fail "The verified archive did not contain the expected Vosk model directory."
	mv "$TEMP_MODEL/vosk-model-small-en-us-0.15" "$MODEL_DIR"
	rm -rf "$TEMP_MODEL"
fi
[[ -d "$MODEL_DIR" ]] || fail "The Vosk model is not available after installation."

step "Initializing configuration"
if [[ ! -f "$CONFIG_DIR/config.json" ]]; then
	cp "$CONFIG_DIR/config.example.json" "$CONFIG_DIR/config.json"
	printf 'Created %s/config.json\n' "$CONFIG_DIR"
else
	printf 'Preserving existing config/config.json\n'
fi

RECOGNITION_BACKEND="$("$VENV_DIR/bin/python" - "$CONFIG_DIR/config.json" <<'PY'
import json
import sys

try:
	with open(sys.argv[1], encoding="utf-8") as file:
		config = json.load(file)
except (OSError, json.JSONDecodeError):
	config = {}
print(config.get("recognition", {}).get("backend", "vosk"))
PY
)"
if [[ "$RECOGNITION_BACKEND" == "sherpa" ]]; then
	step "Installing and verifying the configured Sherpa-ONNX backend"
	PYTHONPATH="$ROOT_DIR/src" "$VENV_DIR/bin/python" -m hukam.models install-sherpa || fail "Sherpa-ONNX could not be installed or its command-phrase preparation check failed. Fix the reported dependency or model issue, then rerun the installer."
else
	printf '\nSherpa-ONNX is optional and was not installed; Vosk remains the active backend.\n'
fi

step "Installing the hukam terminal command"
cat > "$LAUNCHER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$ROOT_DIR"
if [[ ! -x "\$ROOT_DIR/.venv/bin/python" ]]; then
	printf 'Hukam Python environment is missing. Run %s/install.sh to repair it.\\n' "\$ROOT_DIR" >&2
	exit 1
fi
export PYTHONPATH="\$ROOT_DIR/src\${PYTHONPATH:+:\$PYTHONPATH}"
exec "\$ROOT_DIR/.venv/bin/python" -m hukam.cli "\$@"
EOF
chmod 755 "$LAUNCHER"

step "Installing Bash completion"
cat > "$BASH_COMPLETION_DIR/hukam" <<'COMPLETION'
_hukam_completion() {
	local current_word commands
	COMPREPLY=()
	current_word="${COMP_WORDS[COMP_CWORD]}"
	commands="start stop restart enable disable status logs run config repair doctor --version --help"
	if [[ "$COMP_CWORD" -eq 1 ]]; then
		COMPREPLY=( $(compgen -W "$commands" -- "$current_word") )
	fi
}
complete -F _hukam_completion hukam
COMPLETION
printf 'Installed Bash completion: %s/hukam\n' "$BASH_COMPLETION_DIR"

step "Installing the user systemd service"
cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Hukam local voice command listener
After=default.target

[Service]
Type=simple
WorkingDirectory=$ROOT_DIR
ExecStart=$LAUNCHER run
Restart=on-failure
RestartSec=3
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=default.target
EOF
systemctl --user daemon-reload
systemctl --user enable hukam.service

step "Restarting Hukam with the installed version"
systemctl --user restart hukam.service || fail "Installation completed, but Hukam could not restart. Check the service log, fix the issue, then run 'hukam repair'."

step "Installation summary"
printf 'Hukam files: %s\n' "$ROOT_DIR"
printf 'Command: %s\n' "$LAUNCHER"
printf 'Config: %s/config.json\n' "$CONFIG_DIR"
printf 'Logs: %s\n' "$LOG_FILE"
if [[ ":$PATH:" != *":$USER_BIN:"* ]]; then
	printf '\nNOTE: %s is not currently in PATH. Add this to your shell profile:\n' "$USER_BIN"
	printf 'export PATH="$USER_BIN:$PATH"\n'
fi
if systemctl --user is-active --quiet hukam.service; then
	printf '\nHukam service is running with the installed version. Try: hukam status\n'
	if grep -Fq '"start typing"' "$CONFIG_DIR/config.json" && grep -Fq '"stop typing"' "$CONFIG_DIR/config.json"; then
		printf '\nQuick voice test (say either generic English phrase):\n'
		printf '  "Start typing"\n'
		printf '  "Stop typing"\n'
		printf 'Either phrase should produce a harmless confirmation in the service log.\n'
		printf 'Watch the result with: hukam logs\n'
	else
		printf '\nYour existing config was preserved. It does not currently contain the built-in demo phrases.\n'
		printf 'To try the demo, copy the test phrase entry from config/config.example.json into config/config.json, then wait for the automatic reload.\n'
	fi
	printf '\nBash completion is installed for new interactive Bash sessions.\n'
	printf 'If completion is unavailable, install the bash-completion package and start a new shell.\n'
else
	fail "The service did not remain active after restarting. Diagnose with: systemctl --user status hukam.service"
fi

step "Optional graphical control panel"
GUI_PYTHON="/usr/bin/python3"
GUI_AVAILABLE=false
if [[ -x "$GUI_PYTHON" ]] && "$GUI_PYTHON" -c 'import gi; gi.require_version("Gtk", "4.0"); from gi.repository import Gtk' >/dev/null 2>&1; then
	GUI_AVAILABLE=true
fi
GUI_STATE="$ROOT_DIR/.install-state"
GUI_CHOICE=""
if [[ "$GUI_OVERRIDE" != "auto" ]]; then
	GUI_CHOICE="$GUI_OVERRIDE"
elif [[ -f "$GUI_STATE" ]]; then
	GUI_CHOICE="$(sed -n 's/^gui=//p' "$GUI_STATE" | head -n 1)"
	[[ "$GUI_CHOICE" == "enabled" || "$GUI_CHOICE" == "disabled" ]] || GUI_CHOICE=""
fi
if [[ -z "$GUI_CHOICE" ]]; then
	if [[ "$GUI_AVAILABLE" == true && -t 0 ]]; then
		printf 'GTK4 support detected. The GUI is optional and uses the existing service.\n'
		read -r -p "Install the graphical control panel? [y/N] " answer
		case "$answer" in [yY]|[yY][eE][sS]) GUI_CHOICE="enabled" ;; *) GUI_CHOICE="disabled" ;; esac
	else
		GUI_CHOICE="disabled"
		if [[ "$GUI_AVAILABLE" != true ]]; then
			printf 'GTK4 bindings not detected; continuing with the CLI-only installation.\n'
			printf 'On Debian/Ubuntu, install python3-gi and gir1.2-gtk-4.0 to enable the GUI.\n'
		fi
	fi
fi
if [[ "$GUI_CHOICE" == "enabled" && "$GUI_AVAILABLE" != true ]]; then
	if [[ "$GUI_OVERRIDE" == "enabled" ]]; then
		fail "GUI requested but GTK4 bindings are unavailable for /usr/bin/python3. Install python3-gi and gir1.2-gtk-4.0, then rerun with --with-gui."
	fi
	printf "The saved GUI preference is enabled, but GTK4 is unavailable right now. Skipping GUI setup; the core service is unaffected.\\n"
fi
printf 'gui=%s\n' "$GUI_CHOICE" > "$GUI_STATE"
GUI_LAUNCHER="$USER_BIN/hukam-gui"
DATA_HOME="$HOME/.local/share"
if [[ -v XDG_DATA_HOME && -n "$XDG_DATA_HOME" ]]; then DATA_HOME="$XDG_DATA_HOME"; fi
DESKTOP_FILE="$DATA_HOME/applications/hukam.desktop"
ICON_FILE="$DATA_HOME/icons/hicolor/scalable/apps/hukam.svg"
if [[ "$GUI_CHOICE" == "enabled" && "$GUI_AVAILABLE" == true ]]; then
	mkdir -p "$(dirname -- "$DESKTOP_FILE")" "$(dirname -- "$ICON_FILE")"
	cat > "$GUI_LAUNCHER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
export HUKAM_ROOT="$ROOT_DIR"
exec "$GUI_PYTHON" "$ROOT_DIR/src/hukam/gui.py" "\$@"
EOF
	chmod 755 "$GUI_LAUNCHER"
	install -m 644 "$ROOT_DIR/data/icons/hukam.svg" "$ICON_FILE"
	cat > "$DESKTOP_FILE" <<EOF
[Desktop Entry]
Type=Application
Name=Hukam
Comment=Control your local voice commands
Exec="$GUI_LAUNCHER"
TryExec=$GUI_LAUNCHER
Icon=hukam
Terminal=false
Categories=Utility;Accessibility;
StartupNotify=true
EOF
	printf 'Installed optional GTK control panel, application launcher, and icon.\n'
elif [[ "$GUI_CHOICE" == "disabled" ]]; then
	rm -f "$GUI_LAUNCHER" "$DESKTOP_FILE" "$ICON_FILE"
	printf 'GUI not selected; core service remains fully functional.\\n'
else
	printf 'Keeping the existing GUI integration until GTK4 is available again.\\n'
fi
\033[36;1m'
	DIM=

fail() {
	if [[ -t 2 && ! -v NO_COLOR ]]; then
		printf '\033[31;1m\nERROR:\033[0m %s\n' "$1" >&2
	else
		printf '\nERROR: %s\n' "$1" >&2
	fi
	printf 'Fix the issue and rerun: bash "%s/install.sh"\n' "$ROOT_DIR" >&2
	printf 'Installer log: %s\n' "$LOG_FILE" >&2
	exit 1
}

on_error() {
	local code=$?
	printf '\nERROR: installation stopped near line %s (exit %s).\n' "${BASH_LINENO[0]:-unknown}" "$code" >&2
	printf 'Completed steps and existing user data have been preserved. Rerun the installer to resume.\n' >&2
	printf 'Log: %s\n' "$LOG_FILE" >&2
	exit "$code"
}
trap on_error ERR

for tool in curl unzip sha256sum systemctl; do
	command -v "$tool" >/dev/null 2>&1 || fail "Required command '$tool' is missing. Install it with your Linux distribution's package manager."
done

PYTHON=""
for candidate in python3.13 python3.12 python3.11 python3.10; do
	if command -v "$candidate" >/dev/null 2>&1; then
		PYTHON="$candidate"
		break
	fi
done
[[ -n "$PYTHON" ]] || fail "Hukam currently requires Python 3.10–3.13. Python 3.14 is not supported by this dependency set yet."

step "Checking source directory"
[[ -f "$ROOT_DIR/pyproject.toml" && -d "$ROOT_DIR/src/hukam" ]] || fail "The source tree is incomplete. Run this installer from the cloned Hukam directory."
printf 'Hukam directory: %s\n' "$ROOT_DIR"

step "Creating or repairing the isolated Python environment"
if [[ ! -x "$VENV_DIR/bin/python" ]]; then
	"$PYTHON" -m venv "$VENV_DIR" || fail "Could not create the virtual environment. Install your distribution's Python venv/ensurepip package."
fi
"$VENV_DIR/bin/python" -m pip install --upgrade pip
"$VENV_DIR/bin/python" -m pip install "$ROOT_DIR"
"$VENV_DIR/bin/python" -c 'import sounddevice, vosk' || fail "Python dependencies failed their import check. See the pip error above."

step "Checking the Vosk model"
if [[ -d "$MODEL_DIR" ]] && [[ ! -d "$MODEL_DIR/am" || ! -d "$MODEL_DIR/conf" ]]; then
	mv "$MODEL_DIR" "$MODEL_DIR.incomplete.$(date +%Y%m%d%H%M%S)"
	printf 'An incomplete model directory was preserved with an .incomplete suffix.\n'
fi
if [[ ! -d "$MODEL_DIR" ]]; then
	if [[ ! -s "$MODEL_ARCHIVE" ]]; then
		curl --fail --location --continue-at - --retry 5 --retry-delay 2 --connect-timeout 20 "$MODEL_URL" -o "$MODEL_ARCHIVE.part" || fail "Vosk model download failed. Check your internet connection and rerun the installer."
		mv "$MODEL_ARCHIVE.part" "$MODEL_ARCHIVE"
	fi

	printf '%s  %s\n' "$MODEL_SHA256" "$MODEL_ARCHIVE" | sha256sum --check --status || {
		rm -f "$MODEL_ARCHIVE"
		fail "The model archive failed SHA-256 verification. The bad download was removed; rerun the installer."
	}
	rm -rf "$TEMP_MODEL"
	mkdir -p "$TEMP_MODEL"
	unzip -q "$MODEL_ARCHIVE" -d "$TEMP_MODEL"
	[[ -d "$TEMP_MODEL/vosk-model-small-en-us-0.15" ]] || fail "The verified archive did not contain the expected Vosk model directory."
	mv "$TEMP_MODEL/vosk-model-small-en-us-0.15" "$MODEL_DIR"
	rm -rf "$TEMP_MODEL"
fi
[[ -d "$MODEL_DIR" ]] || fail "The Vosk model is not available after installation."

step "Initializing configuration"
if [[ ! -f "$CONFIG_DIR/config.json" ]]; then
	cp "$CONFIG_DIR/config.example.json" "$CONFIG_DIR/config.json"
	printf 'Created %s/config.json\n' "$CONFIG_DIR"
else
	printf 'Preserving existing config/config.json\n'
fi

RECOGNITION_BACKEND="$("$VENV_DIR/bin/python" - "$CONFIG_DIR/config.json" <<'PY'
import json
import sys

try:
	with open(sys.argv[1], encoding="utf-8") as file:
		config = json.load(file)
except (OSError, json.JSONDecodeError):
	config = {}
print(config.get("recognition", {}).get("backend", "vosk"))
PY
)"
if [[ "$RECOGNITION_BACKEND" == "sherpa" ]]; then
	step "Installing and verifying the configured Sherpa-ONNX backend"
	PYTHONPATH="$ROOT_DIR/src" "$VENV_DIR/bin/python" -m hukam.models install-sherpa || fail "Sherpa-ONNX could not be installed or its command-phrase preparation check failed. Fix the reported dependency or model issue, then rerun the installer."
else
	printf '\nSherpa-ONNX is optional and was not installed; Vosk remains the active backend.\n'
fi

step "Installing the hukam terminal command"
cat > "$LAUNCHER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$ROOT_DIR"
if [[ ! -x "\$ROOT_DIR/.venv/bin/python" ]]; then
	printf 'Hukam Python environment is missing. Run %s/install.sh to repair it.\\n' "\$ROOT_DIR" >&2
	exit 1
fi
export PYTHONPATH="\$ROOT_DIR/src\${PYTHONPATH:+:\$PYTHONPATH}"
exec "\$ROOT_DIR/.venv/bin/python" -m hukam.cli "\$@"
EOF
chmod 755 "$LAUNCHER"

step "Installing Bash completion"
cat > "$BASH_COMPLETION_DIR/hukam" <<'COMPLETION'
_hukam_completion() {
	local current_word commands
	COMPREPLY=()
	current_word="${COMP_WORDS[COMP_CWORD]}"
	commands="start stop restart enable disable status logs run config repair doctor --version --help"
	if [[ "$COMP_CWORD" -eq 1 ]]; then
		COMPREPLY=( $(compgen -W "$commands" -- "$current_word") )
	fi
}
complete -F _hukam_completion hukam
COMPLETION
printf 'Installed Bash completion: %s/hukam\n' "$BASH_COMPLETION_DIR"

step "Installing the user systemd service"
cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Hukam local voice command listener
After=default.target

[Service]
Type=simple
WorkingDirectory=$ROOT_DIR
ExecStart=$LAUNCHER run
Restart=on-failure
RestartSec=3
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=default.target
EOF
systemctl --user daemon-reload
systemctl --user enable hukam.service

step "Restarting Hukam with the installed version"
systemctl --user restart hukam.service || fail "Installation completed, but Hukam could not restart. Check the service log, fix the issue, then run 'hukam repair'."

step "Installation summary"
printf 'Hukam files: %s\n' "$ROOT_DIR"
printf 'Command: %s\n' "$LAUNCHER"
printf 'Config: %s/config.json\n' "$CONFIG_DIR"
printf 'Logs: %s\n' "$LOG_FILE"
if [[ ":$PATH:" != *":$USER_BIN:"* ]]; then
	printf '\nNOTE: %s is not currently in PATH. Add this to your shell profile:\n' "$USER_BIN"
	printf 'export PATH="$USER_BIN:$PATH"\n'
fi
if systemctl --user is-active --quiet hukam.service; then
	printf '\nHukam service is running with the installed version. Try: hukam status\n'
	if grep -Fq '"start typing"' "$CONFIG_DIR/config.json" && grep -Fq '"stop typing"' "$CONFIG_DIR/config.json"; then
		printf '\nQuick voice test (say either generic English phrase):\n'
		printf '  "Start typing"\n'
		printf '  "Stop typing"\n'
		printf 'Either phrase should produce a harmless confirmation in the service log.\n'
		printf 'Watch the result with: hukam logs\n'
	else
		printf '\nYour existing config was preserved. It does not currently contain the built-in demo phrases.\n'
		printf 'To try the demo, copy the test phrase entry from config/config.example.json into config/config.json, then wait for the automatic reload.\n'
	fi
	printf '\nBash completion is installed for new interactive Bash sessions.\n'
	printf 'If completion is unavailable, install the bash-completion package and start a new shell.\n'
else
	fail "The service did not remain active after restarting. Diagnose with: systemctl --user status hukam.service"
fi

step "Optional graphical control panel"
GUI_PYTHON="/usr/bin/python3"
GUI_AVAILABLE=false
if [[ -x "$GUI_PYTHON" ]] && "$GUI_PYTHON" -c 'import gi; gi.require_version("Gtk", "4.0"); from gi.repository import Gtk' >/dev/null 2>&1; then
	GUI_AVAILABLE=true
fi
GUI_STATE="$ROOT_DIR/.install-state"
GUI_CHOICE=""
if [[ "$GUI_OVERRIDE" != "auto" ]]; then
	GUI_CHOICE="$GUI_OVERRIDE"
elif [[ -f "$GUI_STATE" ]]; then
	GUI_CHOICE="$(sed -n 's/^gui=//p' "$GUI_STATE" | head -n 1)"
	[[ "$GUI_CHOICE" == "enabled" || "$GUI_CHOICE" == "disabled" ]] || GUI_CHOICE=""
fi
if [[ -z "$GUI_CHOICE" ]]; then
	if [[ "$GUI_AVAILABLE" == true && -t 0 ]]; then
		printf 'GTK4 support detected. The GUI is optional and uses the existing service.\n'
		read -r -p "Install the graphical control panel? [y/N] " answer
		case "$answer" in [yY]|[yY][eE][sS]) GUI_CHOICE="enabled" ;; *) GUI_CHOICE="disabled" ;; esac
	else
		GUI_CHOICE="disabled"
		if [[ "$GUI_AVAILABLE" != true ]]; then
			printf 'GTK4 bindings not detected; continuing with the CLI-only installation.\n'
			printf 'On Debian/Ubuntu, install python3-gi and gir1.2-gtk-4.0 to enable the GUI.\n'
		fi
	fi
fi
if [[ "$GUI_CHOICE" == "enabled" && "$GUI_AVAILABLE" != true ]]; then
	if [[ "$GUI_OVERRIDE" == "enabled" ]]; then
		fail "GUI requested but GTK4 bindings are unavailable for /usr/bin/python3. Install python3-gi and gir1.2-gtk-4.0, then rerun with --with-gui."
	fi
	printf "The saved GUI preference is enabled, but GTK4 is unavailable right now. Skipping GUI setup; the core service is unaffected.\\n"
fi
printf 'gui=%s\n' "$GUI_CHOICE" > "$GUI_STATE"
GUI_LAUNCHER="$USER_BIN/hukam-gui"
DATA_HOME="$HOME/.local/share"
if [[ -v XDG_DATA_HOME && -n "$XDG_DATA_HOME" ]]; then DATA_HOME="$XDG_DATA_HOME"; fi
DESKTOP_FILE="$DATA_HOME/applications/hukam.desktop"
ICON_FILE="$DATA_HOME/icons/hicolor/scalable/apps/hukam.svg"
if [[ "$GUI_CHOICE" == "enabled" && "$GUI_AVAILABLE" == true ]]; then
	mkdir -p "$(dirname -- "$DESKTOP_FILE")" "$(dirname -- "$ICON_FILE")"
	cat > "$GUI_LAUNCHER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
export HUKAM_ROOT="$ROOT_DIR"
exec "$GUI_PYTHON" "$ROOT_DIR/src/hukam/gui.py" "\$@"
EOF
	chmod 755 "$GUI_LAUNCHER"
	install -m 644 "$ROOT_DIR/data/icons/hukam.svg" "$ICON_FILE"
	cat > "$DESKTOP_FILE" <<EOF
[Desktop Entry]
Type=Application
Name=Hukam
Comment=Control your local voice commands
Exec="$GUI_LAUNCHER"
TryExec=$GUI_LAUNCHER
Icon=hukam
Terminal=false
Categories=Utility;Accessibility;
StartupNotify=true
EOF
	printf 'Installed optional GTK control panel, application launcher, and icon.\n'
elif [[ "$GUI_CHOICE" == "disabled" ]]; then
	rm -f "$GUI_LAUNCHER" "$DESKTOP_FILE" "$ICON_FILE"
	printf 'GUI not selected; core service remains fully functional.\\n'
else
	printf 'Keeping the existing GUI integration until GTK4 is available again.\\n'
fi
\033[2m'
	RESET=

fail() {
	if [[ -t 2 && ! -v NO_COLOR ]]; then
		printf '\033[31;1m\nERROR:\033[0m %s\n' "$1" >&2
	else
		printf '\nERROR: %s\n' "$1" >&2
	fi
	printf 'Fix the issue and rerun: bash "%s/install.sh"\n' "$ROOT_DIR" >&2
	printf 'Installer log: %s\n' "$LOG_FILE" >&2
	exit 1
}

on_error() {
	local code=$?
	printf '\nERROR: installation stopped near line %s (exit %s).\n' "${BASH_LINENO[0]:-unknown}" "$code" >&2
	printf 'Completed steps and existing user data have been preserved. Rerun the installer to resume.\n' >&2
	printf 'Log: %s\n' "$LOG_FILE" >&2
	exit "$code"
}
trap on_error ERR

for tool in curl unzip sha256sum systemctl; do
	command -v "$tool" >/dev/null 2>&1 || fail "Required command '$tool' is missing. Install it with your Linux distribution's package manager."
done

PYTHON=""
for candidate in python3.13 python3.12 python3.11 python3.10; do
	if command -v "$candidate" >/dev/null 2>&1; then
		PYTHON="$candidate"
		break
	fi
done
[[ -n "$PYTHON" ]] || fail "Hukam currently requires Python 3.10–3.13. Python 3.14 is not supported by this dependency set yet."

step "Checking source directory"
[[ -f "$ROOT_DIR/pyproject.toml" && -d "$ROOT_DIR/src/hukam" ]] || fail "The source tree is incomplete. Run this installer from the cloned Hukam directory."
printf 'Hukam directory: %s\n' "$ROOT_DIR"

step "Creating or repairing the isolated Python environment"
if [[ ! -x "$VENV_DIR/bin/python" ]]; then
	"$PYTHON" -m venv "$VENV_DIR" || fail "Could not create the virtual environment. Install your distribution's Python venv/ensurepip package."
fi
"$VENV_DIR/bin/python" -m pip install --upgrade pip
"$VENV_DIR/bin/python" -m pip install "$ROOT_DIR"
"$VENV_DIR/bin/python" -c 'import sounddevice, vosk' || fail "Python dependencies failed their import check. See the pip error above."

step "Checking the Vosk model"
if [[ -d "$MODEL_DIR" ]] && [[ ! -d "$MODEL_DIR/am" || ! -d "$MODEL_DIR/conf" ]]; then
	mv "$MODEL_DIR" "$MODEL_DIR.incomplete.$(date +%Y%m%d%H%M%S)"
	printf 'An incomplete model directory was preserved with an .incomplete suffix.\n'
fi
if [[ ! -d "$MODEL_DIR" ]]; then
	if [[ ! -s "$MODEL_ARCHIVE" ]]; then
		curl --fail --location --continue-at - --retry 5 --retry-delay 2 --connect-timeout 20 "$MODEL_URL" -o "$MODEL_ARCHIVE.part" || fail "Vosk model download failed. Check your internet connection and rerun the installer."
		mv "$MODEL_ARCHIVE.part" "$MODEL_ARCHIVE"
	fi

	printf '%s  %s\n' "$MODEL_SHA256" "$MODEL_ARCHIVE" | sha256sum --check --status || {
		rm -f "$MODEL_ARCHIVE"
		fail "The model archive failed SHA-256 verification. The bad download was removed; rerun the installer."
	}
	rm -rf "$TEMP_MODEL"
	mkdir -p "$TEMP_MODEL"
	unzip -q "$MODEL_ARCHIVE" -d "$TEMP_MODEL"
	[[ -d "$TEMP_MODEL/vosk-model-small-en-us-0.15" ]] || fail "The verified archive did not contain the expected Vosk model directory."
	mv "$TEMP_MODEL/vosk-model-small-en-us-0.15" "$MODEL_DIR"
	rm -rf "$TEMP_MODEL"
fi
[[ -d "$MODEL_DIR" ]] || fail "The Vosk model is not available after installation."

step "Initializing configuration"
if [[ ! -f "$CONFIG_DIR/config.json" ]]; then
	cp "$CONFIG_DIR/config.example.json" "$CONFIG_DIR/config.json"
	printf 'Created %s/config.json\n' "$CONFIG_DIR"
else
	printf 'Preserving existing config/config.json\n'
fi

RECOGNITION_BACKEND="$("$VENV_DIR/bin/python" - "$CONFIG_DIR/config.json" <<'PY'
import json
import sys

try:
	with open(sys.argv[1], encoding="utf-8") as file:
		config = json.load(file)
except (OSError, json.JSONDecodeError):
	config = {}
print(config.get("recognition", {}).get("backend", "vosk"))
PY
)"
if [[ "$RECOGNITION_BACKEND" == "sherpa" ]]; then
	step "Installing and verifying the configured Sherpa-ONNX backend"
	PYTHONPATH="$ROOT_DIR/src" "$VENV_DIR/bin/python" -m hukam.models install-sherpa || fail "Sherpa-ONNX could not be installed or its command-phrase preparation check failed. Fix the reported dependency or model issue, then rerun the installer."
else
	printf '\nSherpa-ONNX is optional and was not installed; Vosk remains the active backend.\n'
fi

step "Installing the hukam terminal command"
cat > "$LAUNCHER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$ROOT_DIR"
if [[ ! -x "\$ROOT_DIR/.venv/bin/python" ]]; then
	printf 'Hukam Python environment is missing. Run %s/install.sh to repair it.\\n' "\$ROOT_DIR" >&2
	exit 1
fi
export PYTHONPATH="\$ROOT_DIR/src\${PYTHONPATH:+:\$PYTHONPATH}"
exec "\$ROOT_DIR/.venv/bin/python" -m hukam.cli "\$@"
EOF
chmod 755 "$LAUNCHER"

step "Installing Bash completion"
cat > "$BASH_COMPLETION_DIR/hukam" <<'COMPLETION'
_hukam_completion() {
	local current_word commands
	COMPREPLY=()
	current_word="${COMP_WORDS[COMP_CWORD]}"
	commands="start stop restart enable disable status logs run config repair doctor --version --help"
	if [[ "$COMP_CWORD" -eq 1 ]]; then
		COMPREPLY=( $(compgen -W "$commands" -- "$current_word") )
	fi
}
complete -F _hukam_completion hukam
COMPLETION
printf 'Installed Bash completion: %s/hukam\n' "$BASH_COMPLETION_DIR"

step "Installing the user systemd service"
cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Hukam local voice command listener
After=default.target

[Service]
Type=simple
WorkingDirectory=$ROOT_DIR
ExecStart=$LAUNCHER run
Restart=on-failure
RestartSec=3
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=default.target
EOF
systemctl --user daemon-reload
systemctl --user enable hukam.service

step "Restarting Hukam with the installed version"
systemctl --user restart hukam.service || fail "Installation completed, but Hukam could not restart. Check the service log, fix the issue, then run 'hukam repair'."

step "Installation summary"
printf 'Hukam files: %s\n' "$ROOT_DIR"
printf 'Command: %s\n' "$LAUNCHER"
printf 'Config: %s/config.json\n' "$CONFIG_DIR"
printf 'Logs: %s\n' "$LOG_FILE"
if [[ ":$PATH:" != *":$USER_BIN:"* ]]; then
	printf '\nNOTE: %s is not currently in PATH. Add this to your shell profile:\n' "$USER_BIN"
	printf 'export PATH="$USER_BIN:$PATH"\n'
fi
if systemctl --user is-active --quiet hukam.service; then
	printf '\nHukam service is running with the installed version. Try: hukam status\n'
	if grep -Fq '"start typing"' "$CONFIG_DIR/config.json" && grep -Fq '"stop typing"' "$CONFIG_DIR/config.json"; then
		printf '\nQuick voice test (say either generic English phrase):\n'
		printf '  "Start typing"\n'
		printf '  "Stop typing"\n'
		printf 'Either phrase should produce a harmless confirmation in the service log.\n'
		printf 'Watch the result with: hukam logs\n'
	else
		printf '\nYour existing config was preserved. It does not currently contain the built-in demo phrases.\n'
		printf 'To try the demo, copy the test phrase entry from config/config.example.json into config/config.json, then wait for the automatic reload.\n'
	fi
	printf '\nBash completion is installed for new interactive Bash sessions.\n'
	printf 'If completion is unavailable, install the bash-completion package and start a new shell.\n'
else
	fail "The service did not remain active after restarting. Diagnose with: systemctl --user status hukam.service"
fi

step "Optional graphical control panel"
GUI_PYTHON="/usr/bin/python3"
GUI_AVAILABLE=false
if [[ -x "$GUI_PYTHON" ]] && "$GUI_PYTHON" -c 'import gi; gi.require_version("Gtk", "4.0"); from gi.repository import Gtk' >/dev/null 2>&1; then
	GUI_AVAILABLE=true
fi
GUI_STATE="$ROOT_DIR/.install-state"
GUI_CHOICE=""
if [[ "$GUI_OVERRIDE" != "auto" ]]; then
	GUI_CHOICE="$GUI_OVERRIDE"
elif [[ -f "$GUI_STATE" ]]; then
	GUI_CHOICE="$(sed -n 's/^gui=//p' "$GUI_STATE" | head -n 1)"
	[[ "$GUI_CHOICE" == "enabled" || "$GUI_CHOICE" == "disabled" ]] || GUI_CHOICE=""
fi
if [[ -z "$GUI_CHOICE" ]]; then
	if [[ "$GUI_AVAILABLE" == true && -t 0 ]]; then
		printf 'GTK4 support detected. The GUI is optional and uses the existing service.\n'
		read -r -p "Install the graphical control panel? [y/N] " answer
		case "$answer" in [yY]|[yY][eE][sS]) GUI_CHOICE="enabled" ;; *) GUI_CHOICE="disabled" ;; esac
	else
		GUI_CHOICE="disabled"
		if [[ "$GUI_AVAILABLE" != true ]]; then
			printf 'GTK4 bindings not detected; continuing with the CLI-only installation.\n'
			printf 'On Debian/Ubuntu, install python3-gi and gir1.2-gtk-4.0 to enable the GUI.\n'
		fi
	fi
fi
if [[ "$GUI_CHOICE" == "enabled" && "$GUI_AVAILABLE" != true ]]; then
	if [[ "$GUI_OVERRIDE" == "enabled" ]]; then
		fail "GUI requested but GTK4 bindings are unavailable for /usr/bin/python3. Install python3-gi and gir1.2-gtk-4.0, then rerun with --with-gui."
	fi
	printf "The saved GUI preference is enabled, but GTK4 is unavailable right now. Skipping GUI setup; the core service is unaffected.\\n"
fi
printf 'gui=%s\n' "$GUI_CHOICE" > "$GUI_STATE"
GUI_LAUNCHER="$USER_BIN/hukam-gui"
DATA_HOME="$HOME/.local/share"
if [[ -v XDG_DATA_HOME && -n "$XDG_DATA_HOME" ]]; then DATA_HOME="$XDG_DATA_HOME"; fi
DESKTOP_FILE="$DATA_HOME/applications/hukam.desktop"
ICON_FILE="$DATA_HOME/icons/hicolor/scalable/apps/hukam.svg"
if [[ "$GUI_CHOICE" == "enabled" && "$GUI_AVAILABLE" == true ]]; then
	mkdir -p "$(dirname -- "$DESKTOP_FILE")" "$(dirname -- "$ICON_FILE")"
	cat > "$GUI_LAUNCHER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
export HUKAM_ROOT="$ROOT_DIR"
exec "$GUI_PYTHON" "$ROOT_DIR/src/hukam/gui.py" "\$@"
EOF
	chmod 755 "$GUI_LAUNCHER"
	install -m 644 "$ROOT_DIR/data/icons/hukam.svg" "$ICON_FILE"
	cat > "$DESKTOP_FILE" <<EOF
[Desktop Entry]
Type=Application
Name=Hukam
Comment=Control your local voice commands
Exec="$GUI_LAUNCHER"
TryExec=$GUI_LAUNCHER
Icon=hukam
Terminal=false
Categories=Utility;Accessibility;
StartupNotify=true
EOF
	printf 'Installed optional GTK control panel, application launcher, and icon.\n'
elif [[ "$GUI_CHOICE" == "disabled" ]]; then
	rm -f "$GUI_LAUNCHER" "$DESKTOP_FILE" "$ICON_FILE"
	printf 'GUI not selected; core service remains fully functional.\\n'
else
	printf 'Keeping the existing GUI integration until GTK4 is available again.\\n'
fi
\033[0m'
else
	RED=""
	GREEN=""
	YELLOW=""
	BLUE=""
	CYAN=""
	DIM=""
	RESET=""
fi

STEP_TOTAL=11
STEP_COUNT=0
CURRENT_STEP="Starting installer"

if [[ "$COLOR" == true ]]; then
	printf '%s  H U K A M  %s\n' "$CYAN" "$RESET"
else
	printf 'Hukam\n'
fi
printf 'حکم دو، کام لو۔\n'
printf '%sInstaller log:%s %s\n\n' "$DIM" "$RESET" "$LOG_FILE"

step() {
	((STEP_COUNT += 1))
	CURRENT_STEP="$1"
	local filled=$((STEP_COUNT * 20 / STEP_TOTAL))
	local bar=""
	local i
	for ((i = 0; i < 20; i++)); do
		if ((i < filled)); then bar+="█"; else bar+="░"; fi
	done
	if [[ "$COLOR" == true ]]; then
		printf '%s[%02d/%02d]%s %s%s%s\n' "$BLUE" "$STEP_COUNT" "$STEP_TOTAL" "$RESET" "$CYAN" "$1" "$RESET"
		printf '         %s%s%s %s%d%%%s\n' "$GREEN" "$bar" "$RESET" "$DIM" "$((STEP_COUNT * 100 / STEP_TOTAL))" "$RESET"
	else
		printf '[%02d/%02d] %s\n         [%s] %d%%\n' "$STEP_COUNT" "$STEP_TOTAL" "$1" "$bar" "$((STEP_COUNT * 100 / STEP_TOTAL))"
	fi
}

status() {
	local kind="$1"
	shift
	case "$kind" in
		ok) printf '%s[ OK ]%s %s\n' "$GREEN" "$RESET" "$*" ;;
		skip) printf '%s[SKIP]%s %s\n' "$YELLOW" "$RESET" "$*" ;;
		info) printf '%s[INFO]%s %s\n' "$CYAN" "$RESET" "$*" ;;
		warn) printf '%s[WARN]%s %s\n' "$YELLOW" "$RESET" "$*" ;;
		*) printf '[%s] %s\n' "$kind" "$*" ;;
	esac
}

fail() {
	if [[ -t 2 && ! -v NO_COLOR ]]; then
		printf '\033[31;1m\nERROR:\033[0m %s\n' "$1" >&2
	else
		printf '\nERROR: %s\n' "$1" >&2
	fi
	printf 'Fix the issue and rerun: bash "%s/install.sh"\n' "$ROOT_DIR" >&2
	printf 'Installer log: %s\n' "$LOG_FILE" >&2
	exit 1
}

on_error() {
	local code=$?
	printf '\nERROR: installation stopped near line %s (exit %s).\n' "${BASH_LINENO[0]:-unknown}" "$code" >&2
	printf 'Completed steps and existing user data have been preserved. Rerun the installer to resume.\n' >&2
	printf 'Log: %s\n' "$LOG_FILE" >&2
	exit "$code"
}
trap on_error ERR

for tool in curl unzip sha256sum systemctl; do
	command -v "$tool" >/dev/null 2>&1 || fail "Required command '$tool' is missing. Install it with your Linux distribution's package manager."
done

PYTHON=""
for candidate in python3.13 python3.12 python3.11 python3.10; do
	if command -v "$candidate" >/dev/null 2>&1; then
		PYTHON="$candidate"
		break
	fi
done
[[ -n "$PYTHON" ]] || fail "Hukam currently requires Python 3.10–3.13. Python 3.14 is not supported by this dependency set yet."

step "Checking source directory"
[[ -f "$ROOT_DIR/pyproject.toml" && -d "$ROOT_DIR/src/hukam" ]] || fail "The source tree is incomplete. Run this installer from the cloned Hukam directory."
printf 'Hukam directory: %s\n' "$ROOT_DIR"

step "Creating or repairing the isolated Python environment"
if [[ ! -x "$VENV_DIR/bin/python" ]]; then
	"$PYTHON" -m venv "$VENV_DIR" || fail "Could not create the virtual environment. Install your distribution's Python venv/ensurepip package."
fi
"$VENV_DIR/bin/python" -m pip install --upgrade pip
"$VENV_DIR/bin/python" -m pip install "$ROOT_DIR"
"$VENV_DIR/bin/python" -c 'import sounddevice, vosk' || fail "Python dependencies failed their import check. See the pip error above."

step "Checking the Vosk model"
if [[ -d "$MODEL_DIR" ]] && [[ ! -d "$MODEL_DIR/am" || ! -d "$MODEL_DIR/conf" ]]; then
	mv "$MODEL_DIR" "$MODEL_DIR.incomplete.$(date +%Y%m%d%H%M%S)"
	printf 'An incomplete model directory was preserved with an .incomplete suffix.\n'
fi
if [[ ! -d "$MODEL_DIR" ]]; then
	if [[ ! -s "$MODEL_ARCHIVE" ]]; then
		curl --fail --location --continue-at - --retry 5 --retry-delay 2 --connect-timeout 20 "$MODEL_URL" -o "$MODEL_ARCHIVE.part" || fail "Vosk model download failed. Check your internet connection and rerun the installer."
		mv "$MODEL_ARCHIVE.part" "$MODEL_ARCHIVE"
	fi

	printf '%s  %s\n' "$MODEL_SHA256" "$MODEL_ARCHIVE" | sha256sum --check --status || {
		rm -f "$MODEL_ARCHIVE"
		fail "The model archive failed SHA-256 verification. The bad download was removed; rerun the installer."
	}
	rm -rf "$TEMP_MODEL"
	mkdir -p "$TEMP_MODEL"
	unzip -q "$MODEL_ARCHIVE" -d "$TEMP_MODEL"
	[[ -d "$TEMP_MODEL/vosk-model-small-en-us-0.15" ]] || fail "The verified archive did not contain the expected Vosk model directory."
	mv "$TEMP_MODEL/vosk-model-small-en-us-0.15" "$MODEL_DIR"
	rm -rf "$TEMP_MODEL"
fi
[[ -d "$MODEL_DIR" ]] || fail "The Vosk model is not available after installation."

step "Initializing configuration"
if [[ ! -f "$CONFIG_DIR/config.json" ]]; then
	cp "$CONFIG_DIR/config.example.json" "$CONFIG_DIR/config.json"
	printf 'Created %s/config.json\n' "$CONFIG_DIR"
else
	printf 'Preserving existing config/config.json\n'
fi

RECOGNITION_BACKEND="$("$VENV_DIR/bin/python" - "$CONFIG_DIR/config.json" <<'PY'
import json
import sys

try:
	with open(sys.argv[1], encoding="utf-8") as file:
		config = json.load(file)
except (OSError, json.JSONDecodeError):
	config = {}
print(config.get("recognition", {}).get("backend", "vosk"))
PY
)"
if [[ "$RECOGNITION_BACKEND" == "sherpa" ]]; then
	step "Installing and verifying the configured Sherpa-ONNX backend"
	PYTHONPATH="$ROOT_DIR/src" "$VENV_DIR/bin/python" -m hukam.models install-sherpa || fail "Sherpa-ONNX could not be installed or its command-phrase preparation check failed. Fix the reported dependency or model issue, then rerun the installer."
else
	printf '\nSherpa-ONNX is optional and was not installed; Vosk remains the active backend.\n'
fi

step "Installing the hukam terminal command"
cat > "$LAUNCHER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$ROOT_DIR"
if [[ ! -x "\$ROOT_DIR/.venv/bin/python" ]]; then
	printf 'Hukam Python environment is missing. Run %s/install.sh to repair it.\\n' "\$ROOT_DIR" >&2
	exit 1
fi
export PYTHONPATH="\$ROOT_DIR/src\${PYTHONPATH:+:\$PYTHONPATH}"
exec "\$ROOT_DIR/.venv/bin/python" -m hukam.cli "\$@"
EOF
chmod 755 "$LAUNCHER"

step "Installing Bash completion"
cat > "$BASH_COMPLETION_DIR/hukam" <<'COMPLETION'
_hukam_completion() {
	local current_word commands
	COMPREPLY=()
	current_word="${COMP_WORDS[COMP_CWORD]}"
	commands="start stop restart enable disable status logs run config repair doctor --version --help"
	if [[ "$COMP_CWORD" -eq 1 ]]; then
		COMPREPLY=( $(compgen -W "$commands" -- "$current_word") )
	fi
}
complete -F _hukam_completion hukam
COMPLETION
printf 'Installed Bash completion: %s/hukam\n' "$BASH_COMPLETION_DIR"

step "Installing the user systemd service"
cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Hukam local voice command listener
After=default.target

[Service]
Type=simple
WorkingDirectory=$ROOT_DIR
ExecStart=$LAUNCHER run
Restart=on-failure
RestartSec=3
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=default.target
EOF
systemctl --user daemon-reload
systemctl --user enable hukam.service

step "Restarting Hukam with the installed version"
systemctl --user restart hukam.service || fail "Installation completed, but Hukam could not restart. Check the service log, fix the issue, then run 'hukam repair'."

step "Installation summary"
printf 'Hukam files: %s\n' "$ROOT_DIR"
printf 'Command: %s\n' "$LAUNCHER"
printf 'Config: %s/config.json\n' "$CONFIG_DIR"
printf 'Logs: %s\n' "$LOG_FILE"
if [[ ":$PATH:" != *":$USER_BIN:"* ]]; then
	printf '\nNOTE: %s is not currently in PATH. Add this to your shell profile:\n' "$USER_BIN"
	printf 'export PATH="$USER_BIN:$PATH"\n'
fi
if systemctl --user is-active --quiet hukam.service; then
	printf '\nHukam service is running with the installed version. Try: hukam status\n'
	if grep -Fq '"start typing"' "$CONFIG_DIR/config.json" && grep -Fq '"stop typing"' "$CONFIG_DIR/config.json"; then
		printf '\nQuick voice test (say either generic English phrase):\n'
		printf '  "Start typing"\n'
		printf '  "Stop typing"\n'
		printf 'Either phrase should produce a harmless confirmation in the service log.\n'
		printf 'Watch the result with: hukam logs\n'
	else
		printf '\nYour existing config was preserved. It does not currently contain the built-in demo phrases.\n'
		printf 'To try the demo, copy the test phrase entry from config/config.example.json into config/config.json, then wait for the automatic reload.\n'
	fi
	printf '\nBash completion is installed for new interactive Bash sessions.\n'
	printf 'If completion is unavailable, install the bash-completion package and start a new shell.\n'
else
	fail "The service did not remain active after restarting. Diagnose with: systemctl --user status hukam.service"
fi

step "Optional graphical control panel"
GUI_PYTHON="/usr/bin/python3"
GUI_AVAILABLE=false
if [[ -x "$GUI_PYTHON" ]] && "$GUI_PYTHON" -c 'import gi; gi.require_version("Gtk", "4.0"); from gi.repository import Gtk' >/dev/null 2>&1; then
	GUI_AVAILABLE=true
fi
GUI_STATE="$ROOT_DIR/.install-state"
GUI_CHOICE=""
if [[ "$GUI_OVERRIDE" != "auto" ]]; then
	GUI_CHOICE="$GUI_OVERRIDE"
elif [[ -f "$GUI_STATE" ]]; then
	GUI_CHOICE="$(sed -n 's/^gui=//p' "$GUI_STATE" | head -n 1)"
	[[ "$GUI_CHOICE" == "enabled" || "$GUI_CHOICE" == "disabled" ]] || GUI_CHOICE=""
fi
if [[ -z "$GUI_CHOICE" ]]; then
	if [[ "$GUI_AVAILABLE" == true && -t 0 ]]; then
		printf 'GTK4 support detected. The GUI is optional and uses the existing service.\n'
		read -r -p "Install the graphical control panel? [y/N] " answer
		case "$answer" in [yY]|[yY][eE][sS]) GUI_CHOICE="enabled" ;; *) GUI_CHOICE="disabled" ;; esac
	else
		GUI_CHOICE="disabled"
		if [[ "$GUI_AVAILABLE" != true ]]; then
			printf 'GTK4 bindings not detected; continuing with the CLI-only installation.\n'
			printf 'On Debian/Ubuntu, install python3-gi and gir1.2-gtk-4.0 to enable the GUI.\n'
		fi
	fi
fi
if [[ "$GUI_CHOICE" == "enabled" && "$GUI_AVAILABLE" != true ]]; then
	if [[ "$GUI_OVERRIDE" == "enabled" ]]; then
		fail "GUI requested but GTK4 bindings are unavailable for /usr/bin/python3. Install python3-gi and gir1.2-gtk-4.0, then rerun with --with-gui."
	fi
	printf "The saved GUI preference is enabled, but GTK4 is unavailable right now. Skipping GUI setup; the core service is unaffected.\\n"
fi
printf 'gui=%s\n' "$GUI_CHOICE" > "$GUI_STATE"
GUI_LAUNCHER="$USER_BIN/hukam-gui"
DATA_HOME="$HOME/.local/share"
if [[ -v XDG_DATA_HOME && -n "$XDG_DATA_HOME" ]]; then DATA_HOME="$XDG_DATA_HOME"; fi
DESKTOP_FILE="$DATA_HOME/applications/hukam.desktop"
ICON_FILE="$DATA_HOME/icons/hicolor/scalable/apps/hukam.svg"
if [[ "$GUI_CHOICE" == "enabled" && "$GUI_AVAILABLE" == true ]]; then
	mkdir -p "$(dirname -- "$DESKTOP_FILE")" "$(dirname -- "$ICON_FILE")"
	cat > "$GUI_LAUNCHER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
export HUKAM_ROOT="$ROOT_DIR"
exec "$GUI_PYTHON" "$ROOT_DIR/src/hukam/gui.py" "\$@"
EOF
	chmod 755 "$GUI_LAUNCHER"
	install -m 644 "$ROOT_DIR/data/icons/hukam.svg" "$ICON_FILE"
	cat > "$DESKTOP_FILE" <<EOF
[Desktop Entry]
Type=Application
Name=Hukam
Comment=Control your local voice commands
Exec="$GUI_LAUNCHER"
TryExec=$GUI_LAUNCHER
Icon=hukam
Terminal=false
Categories=Utility;Accessibility;
StartupNotify=true
EOF
	printf 'Installed optional GTK control panel, application launcher, and icon.\n'
elif [[ "$GUI_CHOICE" == "disabled" ]]; then
	rm -f "$GUI_LAUNCHER" "$DESKTOP_FILE" "$ICON_FILE"
	printf 'GUI not selected; core service remains fully functional.\\n'
else
	printf 'Keeping the existing GUI integration until GTK4 is available again.\\n'
fi


if [[ "$COLOR" == true ]]; then
	printf '\n%s✓ Installation complete.%s\n' "$GREEN" "$RESET"
else
	printf '\nInstallation complete.\n'
fi
