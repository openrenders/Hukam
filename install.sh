#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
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
exec > >(tee -a "$LOG_FILE") 2>&1

step() {
	printf '\n==> %s\n' "$1"
}

fail() {
	printf '\nERROR: %s\n' "$1" >&2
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

step "Starting Hukam"
if [[ "${1:-}" == "--repair" ]]; then
	systemctl --user restart hukam.service || true
else
	systemctl --user start hukam.service || true
fi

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
	printf '\nHukam service is running. Try: hukam status\n'
	if grep -Fq '"hukam begin voice test"' "$CONFIG_DIR/config.json" && grep -Fq '"hukam finish voice test"' "$CONFIG_DIR/config.json"; then
		printf '\nQuick voice test (say either phrase clearly):\n'
		printf '  "Hukam begin voice test"\n'
		printf '  "Hukam finish voice test"\n'
		printf 'Both phrases should produce a harmless confirmation in the service log.\n'
		printf 'Watch the result with: hukam logs\n'
	else
		printf '\nYour existing config was preserved. It does not currently contain the built-in demo phrases.\n'
		printf 'To try the demo, copy the test phrase entry from config/config.example.json into config/config.json, then wait for the automatic reload.\n'
	fi
	printf '\nBash completion is installed for new interactive Bash sessions.\n'
	printf 'If completion is unavailable, install the bash-completion package and start a new shell.\n'
else
	printf '\nThe files are installed, but the service did not start. Diagnose with:\n'
	printf '  systemctl --user status hukam.service\n'
	printf '  journalctl --user -u hukam.service -n 80 --no-pager\n'
	printf 'After fixing the issue, run: hukam repair\n'
fi
