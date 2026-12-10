import json
import queue

from hukam.listener import HukamListener


class FakeRecognizer:
	def __init__(self, result):
		self.result = result

	def AcceptWaveform(self, _audio_data):
		return True

	def Result(self):
		return json.dumps(self.result)


def make_listener(tmp_path, transcript, confidences):
	listener = HukamListener(tmp_path)
	listener.phrase_map = {"start dictation": ["/usr/bin/true"]}
	listener.recognizer = FakeRecognizer({
		"text": transcript,
		"result": [
			{"word": word, "conf": confidence}
			for word, confidence in zip(transcript.split(), confidences)
		]
	})
	return listener


def test_unconfigured_transcript_is_not_queued_as_a_command(tmp_path):
	listener = make_listener(tmp_path, "stop listening", [0.99, 0.99])

	listener.audio_callback(b"audio", 5, None, None)

	try:
		listener.recognized.get_nowait()
	except queue.Empty:
		pass
	else:
		raise AssertionError("Unconfigured speech must never enter the command queue.")


def test_exact_configured_transcript_is_queued_with_confidence(tmp_path):
	listener = make_listener(tmp_path, "start dictation", [0.91, 0.88])

	listener.audio_callback(b"audio", 5, None, None)

	assert listener.recognized.get_nowait() == ("start dictation", 0.88)


def test_low_confidence_command_is_rejected(tmp_path, monkeypatch, capsys):
	listener = make_listener(tmp_path, "start dictation", [0.91, 0.42])
	listener.recognition = {"confidence_threshold": 0.65}
	executed = []
	monkeypatch.setattr(
		"hukam.listener.subprocess.Popen",
		lambda command, **_kwargs: executed.append(command)
	)

	listener.execute_command("start dictation", 0.42)

	assert executed == []
	assert "REJECTED" in capsys.readouterr().out


def test_confident_exact_command_is_executed(tmp_path, monkeypatch):
	listener = make_listener(tmp_path, "start dictation", [0.91, 0.88])
	listener.recognition = {"confidence_threshold": 0.65}
	executed = []
	monkeypatch.setattr(
		"hukam.listener.subprocess.Popen",
		lambda command, **_kwargs: executed.append(command)
	)

	listener.execute_command("start dictation", 0.88)

	assert executed == [["/usr/bin/true"]]



def test_sherpa_keyword_match_executes_without_vosk_confidence(tmp_path, monkeypatch):
	listener = make_listener(tmp_path, "start dictation", [0.0, 0.0])
	listener.backend = "sherpa"
	listener.recognition = {"backend": "sherpa", "confidence_threshold": 0.99}
	executed = []
	monkeypatch.setattr(
		"hukam.listener.subprocess.Popen",
		lambda command, **_kwargs: executed.append(command)
	)

	listener.execute_command("start dictation", None)

	assert executed == [["/usr/bin/true"]]
