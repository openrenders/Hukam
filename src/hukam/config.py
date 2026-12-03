"""Configuration loading and validation."""

import json
from pathlib import Path


class ConfigError(ValueError):
	"""Invalid Hukam configuration."""


def load_config(path):
	try:
		data = json.loads(Path(path).read_text(encoding="utf-8"))
	except OSError as error:
		raise ConfigError(f"Cannot read configuration: {error}") from error
	except json.JSONDecodeError as error:
		raise ConfigError(
			f"Invalid JSON at line {error.lineno}, column {error.colno}: {error.msg}"
		) from error

	if not isinstance(data, dict):
		raise ConfigError("The configuration root must be an object.")

	debug = data.get("debug", False)
	if not isinstance(debug, bool):
		raise ConfigError("'debug' must be true or false.")

	audio = data.get("audio", {})
	if not isinstance(audio, dict):
		raise ConfigError("'audio' must be an object.")
	sample_rate = audio.get("sample_rate", 16000)
	block_size = audio.get("block_size", 8000)
	device = audio.get("device")
	if not isinstance(sample_rate, int) or isinstance(sample_rate, bool) or sample_rate <= 0:
		raise ConfigError("'audio.sample_rate' must be a positive integer.")
	if not isinstance(block_size, int) or isinstance(block_size, bool) or block_size <= 0:
		raise ConfigError("'audio.block_size' must be a positive integer.")
	if device is not None and not isinstance(device, (int, str)):
		raise ConfigError("'audio.device' must be null, an integer, or a string.")

	entries = data.get("commands")
	if not isinstance(entries, list) or not entries:
		raise ConfigError("'commands' must be a non-empty list.")

	phrase_map = {}
	duplicates = []
	for index, entry in enumerate(entries):
		if not isinstance(entry, dict):
			raise ConfigError(f"Command entry {index + 1} must be an object.")
		phrases = entry.get("phrases")
		command = entry.get("command")
		if not isinstance(phrases, list) or not phrases:
			raise ConfigError(f"Entry {index + 1} needs a non-empty 'phrases' list.")
		if (
			not isinstance(command, list)
			or not command
			or not all(isinstance(arg, str) and arg.strip() for arg in command)
		):
			raise ConfigError(f"Entry {index + 1} needs a non-empty string-array 'command'.")
		for phrase in phrases:
			if not isinstance(phrase, str) or not phrase.strip():
				raise ConfigError(f"Entry {index + 1} contains an invalid phrase.")
			normalized = " ".join(phrase.casefold().split())
			if normalized in phrase_map:
				duplicates.append(normalized)
			else:
				phrase_map[normalized] = command

	if not phrase_map:
		raise ConfigError("No usable voice phrases were found.")
	return {
		"debug": debug,
		"audio": {"sample_rate": sample_rate, "block_size": block_size, "device": device},
		"phrase_map": phrase_map,
		"duplicates": duplicates
	}
