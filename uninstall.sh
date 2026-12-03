#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
LAUNCHER="$HOME/.local/bin/hukam"
SERVICE_FILE="$HOME/.config/systemd/user/hukam.service"

printf 'This removes Hukam command-line and systemd integration.\n'
printf 'Installation directory: %s\n' "$ROOT_DIR"
read -r -p "Also delete the cloned directory, including config and model? [y/N] " answer

systemctl --user disable --now hukam.service 2>/dev/null || true
rm -f "$SERVICE_FILE" "$LAUNCHER"
systemctl --user daemon-reload

case "$answer" in
	[yY]|[yY][eE][sS])
		case "$ROOT_DIR" in
			"$HOME"/*) rm -rf -- "$ROOT_DIR" ;;
			*) printf 'Refusing to delete a directory outside HOME: %s\n' "$ROOT_DIR" >&2; exit 1 ;;
		esac
		printf 'Hukam application, config, and model removed.\n'
		;;
	*)
		printf 'Command and service removed. Your Hukam directory and data were kept.\n'
		;;
esac
