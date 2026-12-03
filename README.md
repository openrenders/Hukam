# Hukam

**Hukam** (حکم) is a lightweight, local-first voice command daemon for Linux.

> حکم دو، کام ہو۔
> Give the command, get the job done.

Hukam continuously listens for configured phrases using offline Vosk speech recognition and runs their associated commands. Normal command recognition uses a constrained grammar containing only configured phrases. Commands are argument arrays and are never interpreted by a shell.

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

Two small integration files are created outside the directory:

- `~/.local/bin/hukam` — command-line launcher
- `~/.config/systemd/user/hukam.service` — user service definition
- `~/.local/share/bash-completion/completions/hukam` — Bash subcommand completion

No root privileges or system-wide Python packages are required. If `~/.local/bin` is not in your PATH, add it to your shell profile:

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

The default configuration includes two distinctive test phrases:

- **“Hukam begin voice test”**
- **“Hukam finish voice test”**

Say either phrase clearly while the service is running. Hukam should recognize the configured phrase and write a harmless confirmation to its service log. Watch the log with:

```bash
hukam logs
```

These phrases are included in the constrained recognition grammar. Recognition still depends on microphone quality, pronunciation, and the installed Vosk model.

### Speech recognition debug mode

If Hukam has trouble recognizing how you say its name, enable the top-level `debug` option in `config/config.json`:

```json
{
	"debug": true,
	"audio": {
		"sample_rate": 16000,
		"block_size": 8000,
		"device": null
	},
	"commands": [
		{
			"phrases": ["hello hukam", "hello hookum"],
			"command": ["/usr/bin/notify-send", "Hukam", "Command received"]
		}
	]
}
```

Save the file and wait about a second for the automatic configuration reload. No service restart is needed. Then watch:

```bash
hukam logs
```

With debug enabled, Hukam runs a second Vosk recognizer using the model's broader vocabulary and logs changing partial transcripts as `DEBUG partial:` plus completed utterances as `DEBUG heard:`. This lets you see what the model thinks it heard even when the words do not match any configured command phrase.

**Important:** debug transcripts are for diagnosis only. They do not run commands and do not change the configured command grammar. Add the spellings/wording that appear in `DEBUG heard:` to the relevant command's `phrases` list if you want Hukam to recognize them as commands. Set `"debug": false` when finished; the setting also reloads automatically. Debug mode uses extra CPU because it runs a second recognizer.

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
- `commands` — phrase lists and their command argument arrays.

Other behavior:

- Multiple phrases can map to the same command.
- Each command is an argument array; shell expansion, pipes, and redirects are not implied.
- Phrase and debug changes reload automatically while the listener is running.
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

Run `bash uninstall.sh`. It removes the command launcher and user service, then asks whether to delete the cloned directory too. Keeping the directory preserves your configuration and model.

## Privacy

Speech recognition runs locally using Vosk. Hukam does not send microphone audio to a remote recognition service. Configured commands may have their own network behavior. When debug mode is enabled, recognized speech is written to the local systemd journal.

## Model attribution

The default model is Vosk `vosk-model-small-en-us-0.15`, created by Alpha Cephei and distributed under Apache-2.0 terms. See the [Vosk model catalogue](https://alphacephei.com/vosk/models).

## License

A license for Hukam's own source code has not yet been selected. Until one is added, no license to reuse or redistribute the project's code is granted.
