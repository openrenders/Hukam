import json

import pytest

from hukam.config import ConfigError, load_config
from hukam.listener import minimum_word_confidence, normalize_phrase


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
	assert result["debug"] is False
	assert result["recognition"]["confidence_threshold"] == 0.65


def test_debug_option_is_loaded(tmp_path):
	path = tmp_path / "config.json"
	write_config(path, {
		"debug": True,
		"commands": [
			{"phrases": ["hello"], "command": ["/usr/bin/true"]}
		]
	})
	assert load_config(path)["debug"] is True


def test_invalid_debug_option_is_rejected(tmp_path):
	path = tmp_path / "config.json"
	write_config(path, {
		"debug": "yes",
		"commands": [
			{"phrases": ["hello"], "command": ["/usr/bin/true"]}
		]
	})
	with pytest.raises(ConfigError, match="'debug' must be true or false"):
		load_config(path)


def test_confidence_threshold_is_loaded(tmp_path):
	path = tmp_path / "config.json"
	write_config(path, {
		"recognition": {"confidence_threshold": 0.82},
		"commands": [
			{"phrases": ["hello"], "command": ["/usr/bin/true"]}
		]
	})
	assert load_config(path)["recognition"]["confidence_threshold"] == 0.82


@pytest.mark.parametrize("value", [-0.1, 1.1, True, "0.7"])
def test_invalid_confidence_threshold_is_rejected(tmp_path, value):
	path = tmp_path / "config.json"
	write_config(path, {
		"recognition": {"confidence_threshold": value},
		"commands": [
			{"phrases": ["hello"], "command": ["/usr/bin/true"]}
		]
	})
	with pytest.raises(ConfigError, match="confidence_threshold"):
		load_config(path)


def test_invalid_recognition_section_is_rejected(tmp_path):
	path = tmp_path / "config.json"
	write_config(path, {
		"recognition": [],
		"commands": [
			{"phrases": ["hello"], "command": ["/usr/bin/true"]}
		]
	})
	with pytest.raises(ConfigError, match="'recognition' must be an object"):
		load_config(path)


def test_minimum_word_confidence_uses_weakest_word():
	assert minimum_word_confidence({
		"result": [
			{"word": "open", "conf": 0.96},
			{"word": "browser", "conf": 0.71}
		]
	}) == 0.71


def test_minimum_word_confidence_rejects_missing_or_invalid_scores():
	assert minimum_word_confidence({"text": "open browser"}) is None
	assert minimum_word_confidence({
		"result": [{"word": "open"}]
	}) is None
	assert minimum_word_confidence({
		"result": [{"word": "open", "conf": float("nan")}]
	}) is None


def test_normalize_phrase():
	assert normalize_phrase("  START   Dictation  ") == "start dictation"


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



def test_recognition_backend_defaults_to_vosk(tmp_path):
	path = tmp_path / "config.json"
	write_config(path, {
		"commands": [
			{"phrases": ["hello"], "command": ["/usr/bin/true"]}
		]
	})
	result = load_config(path)
	assert result["recognition"]["backend"] == "vosk"
	assert result["recognition"]["sherpa_threshold"] == 0.25


def test_sherpa_backend_and_threshold_are_loaded(tmp_path):
	path = tmp_path / "config.json"
	write_config(path, {
		"recognition": {
			"backend": "sherpa",
			"sherpa_threshold": 0.4
		},
		"commands": [
			{"phrases": ["hello"], "command": ["/usr/bin/true"]}
		]
	})
	result = load_config(path)
	assert result["recognition"]["backend"] == "sherpa"
	assert result["recognition"]["sherpa_threshold"] == 0.4


@pytest.mark.parametrize("value", ["whisper", "Vosk", None, [], {}])
def test_invalid_recognition_backend_is_rejected(tmp_path, value):
	path = tmp_path / "config.json"
	write_config(path, {
		"recognition": {"backend": value},
		"commands": [
			{"phrases": ["hello"], "command": ["/usr/bin/true"]}
		]
	})
	with pytest.raises(ConfigError, match="recognition.backend"):
		load_config(path)


@pytest.mark.parametrize("value", [-0.1, 1.1, True, "0.7"])
def test_invalid_sherpa_threshold_is_rejected(tmp_path, value):
	path = tmp_path / "config.json"
	write_config(path, {
		"recognition": {"sherpa_threshold": value},
		"commands": [
			{"phrases": ["hello"], "command": ["/usr/bin/true"]}
		]
	})
	with pytest.raises(ConfigError, match="sherpa_threshold"):
		load_config(path)


def test_newline_in_phrase_is_rejected(tmp_path):
	path = tmp_path / "config.json"
	write_config(path, {
		"commands": [
			{"phrases": ["hello\nworld"], "command": ["/usr/bin/true"]}
		]
	})
	with pytest.raises(ConfigError, match="invalid phrase"):
		load_config(path)
