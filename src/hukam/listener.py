"""Vosk microphone listener with exact-match command verification."""

import json
import math
import queue
import subprocess
import threading
import time
from pathlib import Path

import sounddevice as sd
from vosk import KaldiRecognizer, Model

from hukam.config import ConfigError, load_config


def normalize_phrase(text):
	return " ".join(text.casefold().split())


def minimum_word_confidence(result):
	"""Return the weakest recognized word confidence, or None if unavailable."""
	words = result.get("result")
	if not isinstance(words, list) or not words:
		return None

	confidences = []
	for word in words:
		if not isinstance(word, dict):
			return None
		confidence = word.get("conf")
		if (
			not isinstance(confidence, (int, float))
			or isinstance(confidence, bool)
			or not math.isfinite(confidence)
			or not 0.0 <= confidence <= 1.0
		):
			return None
		confidences.append(float(confidence))
	return min(confidences)


class HukamListener:
	def __init__(self, root):
		self.root = Path(root).resolve()
		self.config_path = self.root / "config" / "config.json"
		self.model_path = self.root / "model" / "vosk-model-small-en-us-0.15"
		self.recognized = queue.SimpleQueue()
		self.debug_messages = queue.SimpleQueue()
		self.recognizer_lock = threading.Lock()
		self.recognizer = None
		self.debug_enabled = False
		self.last_debug_partial = ""
		self.model = None
		self.phrase_map = {}
		self.audio = {}
		self.recognition = {"confidence_threshold": 0.65}
		self.signature = None
		self.last_check = 0.0

	def file_signature(self):
		try:
			stat = self.config_path.stat()
			return stat.st_mtime_ns, stat.st_size
		except OSError:
			return None

	def make_recognizer(self, sample_rate):
		# Do not constrain the decoder to command phrases: a grammar can force
		# unrelated speech into one of its allowed commands.
		recognizer = KaldiRecognizer(self.model, sample_rate)
		recognizer.SetWords(True)
		return recognizer

	def report_duplicates(self, duplicates):
		for phrase in duplicates:
			print(f"WARNING: duplicate phrase ignored: {phrase!r}", flush=True)

	def load_initial_config(self):
		loaded = load_config(self.config_path)
		self.phrase_map = loaded["phrase_map"]
		self.audio = loaded["audio"]
		self.recognition = loaded["recognition"]
		self.debug_enabled = loaded["debug"]
		self.signature = self.file_signature()
		self.report_duplicates(loaded["duplicates"])
		self.recognizer = self.make_recognizer(self.audio["sample_rate"])
		if self.debug_enabled:
			print(
				"DEBUG: unrestricted speech recognition is enabled. "
				"Use 'hukam logs' to view partial and final transcripts.",
				flush=True
			)

	def reload_if_changed(self):
		now = time.monotonic()
		if now - self.last_check < 1.0:
			return
		self.last_check = now
		signature = self.file_signature()
		if signature is None or signature == self.signature:
			return

		try:
			loaded = load_config(self.config_path)
			new_recognizer = self.make_recognizer(self.audio["sample_rate"])
		except (ConfigError, OSError, ValueError) as error:
			self.signature = signature
			print(
				f"WARNING: configuration reload failed; retaining the previous "
				f"working configuration. Fix config/config.json and save it again. "
				f"Details: {error}",
				flush=True
			)
			return

		audio_changed = loaded["audio"] != self.audio
		debug_changed = loaded["debug"] != self.debug_enabled
		with self.recognizer_lock:
			self.recognizer = new_recognizer
			self.last_debug_partial = ""
		self.phrase_map = loaded["phrase_map"]
		self.audio = loaded["audio"]
		self.recognition = loaded["recognition"]
		self.debug_enabled = loaded["debug"]
		self.signature = signature
		self.report_duplicates(loaded["duplicates"])
		print(f"Configuration reloaded: {len(self.phrase_map)} phrases.", flush=True)
		if debug_changed:
			state = "enabled" if self.debug_enabled else "disabled"
			print(f"DEBUG: unrestricted speech recognition {state}.", flush=True)
		if audio_changed:
			print(
				"NOTE: audio-device settings changed; restart Hukam to apply them.",
				flush=True
			)

	def audio_callback(self, indata, frames, time_info, status):
		if status:
			print(f"Audio warning: {status}", flush=True)
		audio_data = bytes(indata)
		with self.recognizer_lock:
			if self.recognizer is None:
				return
			if self.recognizer.AcceptWaveform(audio_data):
				result = json.loads(self.recognizer.Result())
				phrase = normalize_phrase(result.get("text", ""))
				confidence = minimum_word_confidence(result)
				if phrase:
					if phrase in self.phrase_map:
						self.recognized.put((phrase, confidence))
					if self.debug_enabled:
						self.debug_messages.put(("heard", phrase, confidence))
				self.last_debug_partial = ""
			elif self.debug_enabled:
				result = json.loads(self.recognizer.PartialResult())
				partial = " ".join(result.get("partial", "").split())
				if partial and partial != self.last_debug_partial:
					self.debug_messages.put(("partial", partial, None))
					self.last_debug_partial = partial

	def execute_command(self, phrase, confidence):
		command = self.phrase_map.get(phrase)
		if command is None:
			return

		threshold = self.recognition["confidence_threshold"]
		if confidence is None or confidence < threshold:
			value = "unavailable" if confidence is None else f"{confidence:.2f}"
			print(
				f"REJECTED: {phrase!r} (minimum word confidence {value}; "
				f"required {threshold:.2f})",
				flush=True
			)
			return

		print(f"COMMAND: {phrase} (confidence: {confidence:.2f})", flush=True)
		try:
			subprocess.Popen(command, close_fds=True)
		except OSError as error:
			print(f"ERROR: could not execute {command[0]!r}: {error}", flush=True)

	def run(self):
		if not self.model_path.is_dir():
			raise RuntimeError(
				f"Vosk model is missing: {self.model_path}. Run ./install.sh to repair."
			)
		print("Loading Vosk model...", flush=True)
		self.model = Model(str(self.model_path))
		self.load_initial_config()
		settings = self.audio
		print(
			f"Loaded {len(self.phrase_map)} phrases. Listening with unrestricted "
			f"recognition (minimum word confidence "
			f"{self.recognition['confidence_threshold']:.2f})...",
			flush=True
		)

		try:
			with sd.RawInputStream(
				samplerate=settings["sample_rate"],
				blocksize=settings["block_size"],
				dtype="int16",
				channels=1,
				device=settings["device"],
				callback=self.audio_callback
			):
				while True:
					self.reload_if_changed()
					while True:
						try:
							phrase, confidence = self.recognized.get_nowait()
						except queue.Empty:
							break
						self.execute_command(phrase, confidence)
					while True:
						try:
							kind, text, confidence = self.debug_messages.get_nowait()
						except queue.Empty:
							break
						if kind == "partial":
							print(f"DEBUG partial: {text}", flush=True)
						else:
							detail = (
								"unavailable" if confidence is None
								else f"{confidence:.2f}"
							)
							print(
								f"DEBUG heard: {text} "
								f"(minimum word confidence: {detail})",
								flush=True
							)
					time.sleep(0.1)
		except KeyboardInterrupt:
			print("Hukam stopped.", flush=True)
		except sd.PortAudioError as error:
			raise RuntimeError(
				f"Microphone/audio error: {error}. Check microphone permissions, "
				"connection, and config/config.json audio.device."
			) from error
