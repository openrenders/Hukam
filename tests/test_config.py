import json

import pytest

from hukam.config import ConfigError, load_config


def write_config(path, data):
	path.write_text(json.dumps(data), encoding="utf-8")


def test_multiple_phrases_map_to_one_command(tmp_path):
	path = tmp_path / "config.json"
	write_config(path, {"commands": [
		{"phrases": ["Hey Computer", "start typing"], "command": ["/usr/bin/true"]}
	]})
	result = load_config(path)
	assert result["phrase_map"] == {
		"hey computer": ["/usr/bin/true"],
		"start typing": ["/usr/bin/true"]
	}


def test_duplicate_phrase_is_ignored(tmp_path):
	path = tmp_path / "config.json"
	write_config(path, {"commands": [
		{"phrases": ["hello", "hello"], "command": ["/usr/bin/true"]}
	]})
	result = load_config(path)
	assert result["phrase_map"] == {"hello": ["/usr/bin/true"]}
	assert result["duplicates"] == ["hello"]


def test_invalid_command_is_rejected(tmp_path):
	path = tmp_path / "config.json"
	write_config(path, {"commands": [
		{"phrases": ["hello"], "command": "echo hello"}
	]})
	with pytest.raises(ConfigError):
		load_config(path)


def test_invalid_json_has_location(tmp_path):
	path = tmp_path / "config.json"
	path.write_text("{", encoding="utf-8")
	with pytest.raises(ConfigError, match="line 1"):
		load_config(path)
