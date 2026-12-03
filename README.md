# Hukam

**Hukam** (حکم) is a lightweight, local-first voice command daemon for Linux.

> حکم دو، کام لو۔
> Hukam do, kaam lo.

Hukam continuously listens for configured phrases using offline Vosk speech recognition and runs their associated commands. Recognition uses the model's unrestricted vocabulary; a command runs only when the completed transcript exactly matches a configured phrase and every recognized word meets the confidence threshold. Commands are argument arrays and are never interpreted by a shell.

## Design goals

Hukam is designed to run on modest and low-power computers. It uses Vosk's small English model by default rather than requiring a larger, more resource-intensive speech model. The trade-off is that recognition is vocabulary- and pronunciation-sensitive: uncommon names and words may be missing from the model entirely.

Hukam's name is the application name, not a required spoken wake word. Commands are recognized independently, without prefixes or wake words. Because the unrestricted decoder is used to avoid grammar-forced false matches, recognition may use more CPU than the former restricted-grammar mode.

## Status

Early implementation. The initial target is Linux with systemd user services, Python 3.10–3.13, and a working PortAudio-compatible microphone input. Python 3.14 is not yet supported by this release's dependency declaration.

## Install

Clone the repository and run:

```bash
git clone https://github.com/openrenders/Hukam.git
cd Hukam
bash install.sh
```

The installer is designed to be safely rerun after interruption. It checks each step, reuses completed work, verifies the model archive with SHA-256 before extraction, and never overwrites an existing `config/config.json`.

Everything belonging to the application stays inside the cloned directory:

- `.venv/` — isolated Python environment
- `model/` — downloaded Vosk model
- `config/config.json` — your personal configuration
- `logs/install.log` — installer output

The following per-user integration files are created outside the directory:

- `~/.local/bin/hukam` — command-line launcher
- `~/.config/systemd/user/hukam.service` — user service definition
- `~/.local/share/bash-completion/completions/hukam` — Bash subcommand completion

No root privileges or system-wide Python packages are required for the core service.

### Optional graphical control panel

The installer can also install a small native GTK4 control panel. It controls the existing systemd user service and never starts a second microphone listener.

If GTK4 Python bindings are detected, the installer asks whether to install the GUI on a first interactive install. Your choice is remembered in `.install-state` for later runs. Override the choice at any time:

```bash
bash install.sh --with-gui
bash install.sh --without-gui
```

The GUI requires GTK4 introspection bindings for the system Python. On Debian/Ubuntu, these are provided by `python3-gi` and `gir1.2-gtk-4.0`. The installer does not install system packages or invoke sudo. Without GTK4, the CLI and voice service still work normally.

When enabled, the GUI adds a `hukam-gui` launcher, an application-menu entry, and the Hukam SVG icon. Its compact command manager lets you add and remove commands and their trigger phrases, including multiple phrases for one command. It also has a toggleable right-hand log sidebar that refreshes automatically with newest entries at the top. Service controls, speech-debug logging, and the minimum word-confidence setting are available in the main window. Changes are saved atomically and automatically reloaded by the listener; the raw JSON is not exposed in the GUI.

If `~/.local/bin` is not in your PATH, add this to your shell profile:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

After cloning, the installer can be run again at any time to repair or resume installation. Existing config and a valid model are preserved.

## Commands

```bash
hukam status
hukam start
hukam stop
hukam restart
hukam enable
hukam disable
hukam logs
hukam config
hukam doctor
hukam repair
```

### First voice test

The default configuration includes two generic English test phrases:

- **“Start typing”**
- **“Stop typing”**

These are mapped to a harmless log message; they do not type or control anything. Say either phrase while the service is running and check:

```bash
hukam logs
```

The small English model is not guaranteed to recognize every voice, accent, microphone, or phrase. These are starting examples, not universal wake words. Choose phrases that are distinct from ordinary conversation and verify what your microphone/model combination recognizes.

### Speech recognition debug mode

To inspect what the model hears, enable the top-level `debug` option in `config/config.json`:

```json
{
	"debug": true,
	"audio": {
		"sample_rate": 16000,
		"block_size": 8000,
		"device": null
	},
	"recognition": {
		"confidence_threshold": 0.65
	},
	"commands": [
		{
			"phrases": ["hello computer", "computer start"],
			"command": ["/usr/bin/notify-send", "Hukam", "Command received"]
		}
	]
}
```

Save the file and wait about a second for the automatic configuration reload. No service restart is needed. Then watch:

```bash
hukam logs
```

Debug mode logs partial transcripts as `DEBUG partial:` and completed unrestricted transcripts as `DEBUG heard:`, including the weakest word-confidence score. Debug mode does not start a second recognizer and does not change command matching. Set `"debug": false` when finished if you do not want recognized speech written to the journal.

### Bash completion

The installer installs completion definitions for Hukam subcommands in the standard per-user Bash completion directory. The system `bash-completion` package must be installed for interactive completion to load. Start a new Bash session after installation.

Run the listener in the foreground for troubleshooting:

```bash
hukam run
```

## Configuration

Edit `config/config.json`. The installer copies `config/config.example.json` only if the personal config does not already exist.

- `debug` — optional boolean; defaults to `false`. When enabled, logs unrestricted partial and final speech transcripts.
- `audio.sample_rate` — microphone sample rate (default `16000`).
- `audio.block_size` — audio callback block size (default `8000`).
- `audio.device` — input device name/index, or `null` for the system default.
- `recognition.confidence_threshold` — minimum confidence required for **every word** in a recognized command (default `0.65`, range `0.0`–`1.0`).
- `commands` — phrase lists and their command argument arrays.

A command is executed only when the unrestricted final transcript exactly matches one configured phrase and every word's confidence is at least the configured threshold. If Vosk does not provide word-level confidence data, Hukam rejects the candidate rather than running it. This is a conservative filter, not a guarantee that speech recognition can never make a mistake. Raise the threshold to reject more uncertain matches; lower it if your voice or microphone consistently produces low scores.

Other behavior:

- Multiple phrases can map to the same command.
- Each command is an argument array; shell expansion, pipes, and redirects are not implied.
- Phrase, confidence threshold, and debug changes reload automatically while the listener is running.
- Invalid edits do not replace the last known-good configuration.
- Duplicate phrases are ignored after their first occurrence and reported when that config revision is loaded.
- Audio-device settings take effect after restarting the service.

**Security:** configured commands run with your user account's permissions. Only configure commands you trust. Debug logs contain recognized speech, so disable debug when you have finished testing.

## Repair and recovery

If installation is interrupted, rerun:

```bash
bash install.sh
```

If you move the cloned directory, run the installer again from its new location. It refreshes the command launcher and service paths.

For diagnostics:

```bash
hukam doctor
systemctl --user status hukam.service
journalctl --user -u hukam.service -n 80 --no-pager
```

## Uninstall

Run `bash uninstall.sh`. It removes the command launcher, optional GUI launcher/menu entry/icon, and user service, then asks whether to delete the cloned directory too. Keeping the directory preserves your configuration and model.

## Privacy

Speech recognition runs locally using Vosk. Hukam does not send microphone audio to a remote recognition service. Configured commands may have their own network behavior. When debug mode is enabled, recognized speech is written to the local systemd journal.

## Model attribution

The default model is Vosk `vosk-model-small-en-us-0.15`, created by Alpha Cephei and distributed under Apache-2.0 terms. See the [Vosk model catalogue](https://alphacephei.com/vosk/models).

## License

A license for Hukam's own source code has not yet been selected. Until one is added, no license to reuse or redistribute the project's code is granted.
