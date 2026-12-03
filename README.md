# Hukam

**Hukam** (حکم) is a lightweight, local-first voice command daemon for Linux.

It listens for configured spoken phrases using offline speech recognition and runs the corresponding commands on your system.

> حکم دو، کام ہو۔
> Give the command, get it done.

## Status

Hukam is under active development. The initial goal is a simple, dependable user-level service with editable JSON configuration.

## Planned capabilities

- Offline speech recognition powered by [Vosk](https://alphacephei.com/vosk/).
- Exact phrase matching using a constrained recognition grammar.
- Multiple phrases mapped to the same command.
- Commands configured as argument arrays; no shell interpretation.
- Automatic configuration reloads while running.
- Invalid configuration does not replace the last known-good configuration.
- User-level systemd service.

Features will be documented here as they are implemented and tested.

## Development

The initial implementation targets Linux with Python, Vosk, and PortAudio-compatible audio input.

Installation instructions will be added once the installer and supported model download are ready.

## Configuration

A configuration example will be provided in the repository as the implementation takes shape.

Commands are executed with the permissions of the user running Hukam. Only configure commands you trust.

## Privacy

Speech recognition is performed locally. Hukam is designed not to send microphone audio to a remote speech-recognition service.

## License

A project license has not yet been selected. Until one is added, no license to reuse or redistribute this project's code is granted.
