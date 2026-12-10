"""Sherpa-ONNX streaming keyword-spotting backend."""

import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import numpy as np
import sherpa_onnx

from hukam.models import model_is_installed, model_path


def normalize_phrase(text):
	return " ".join(text.casefold().split())


def build_keyword_file(root, phrases):
	model_dir = model_path(root)
	if not model_is_installed(root):
		raise RuntimeError(
			"Sherpa-ONNX model is missing. Open the Hukam GUI and download it."
		)

	cli_path = Path(sys.executable).with_name("sherpa-onnx-cli")
	if not cli_path.is_file():
		found = shutil.which("sherpa-onnx-cli")
		if not found:
			raise RuntimeError("The Sherpa-ONNX text2token tool is missing. Use the GUI's Download button to install the optional runtime.")
		cli_path = Path(found)

	raw_lines = []
	keyword_map = {}
	for index, phrase in enumerate(sorted(phrases), start=1):
		alias = f"HUKAM_{index:05d}"
		display_phrase = " ".join(phrase.upper().split())
		raw_lines.append(f"{display_phrase} @{alias}")
		keyword_map[normalize_phrase(display_phrase)] = phrase
		keyword_map[normalize_phrase(alias)] = phrase

	with tempfile.TemporaryDirectory(prefix="hukam-keywords-") as temp_dir:
		raw_path = Path(temp_dir) / "keywords_raw.txt"
		output_path = model_dir / "keywords.txt"
		temp_output = model_dir / "keywords.txt.tmp"
		raw_path.write_text("\n".join(raw_lines) + "\n", encoding="utf-8")
		try:
			subprocess.run(
				[
					str(cli_path), "text2token",
					"--tokens", str(model_dir / "tokens.txt"),
					"--tokens-type", "bpe",
					"--bpe-model", str(model_dir / "bpe.model"),
					str(raw_path), str(temp_output)
				],
				check=True,
				capture_output=True,
				text=True
			)
			temp_output.replace(output_path)
		except FileNotFoundError as error:
			raise RuntimeError(
				"The Sherpa-ONNX command-line tools are missing. "
				"Use the GUI's Download button to install the optional runtime."
			) from error
		except subprocess.CalledProcessError as error:
			detail = (error.stderr or error.stdout or "").strip()
			raise RuntimeError("Could not prepare command phrases for Sherpa: " + detail) from error
		finally:
			temp_output.unlink(missing_ok=True)

	return output_path, keyword_map


class SherpaKeywordRecognizer:
	def __init__(self, root, sample_rate, phrases, threshold=0.25):
		if sample_rate != 16000:
			raise RuntimeError(
				"Sherpa keyword spotting currently requires a 16000 Hz microphone rate."
			)
		self.keywords_file, self.keyword_map = build_keyword_file(root, phrases)
		model_dir = model_path(root)
		self.spotter = sherpa_onnx.KeywordSpotter(
			tokens=str(model_dir / "tokens.txt"),
			encoder=str(model_dir / "encoder-epoch-12-avg-2-chunk-16-left-64.int8.onnx"),
			decoder=str(model_dir / "decoder-epoch-12-avg-2-chunk-16-left-64.int8.onnx"),
			joiner=str(model_dir / "joiner-epoch-12-avg-2-chunk-16-left-64.int8.onnx"),
			num_threads=1,
			max_active_paths=4,
			keywords_file=str(self.keywords_file),
			keywords_score=1.0,
			keywords_threshold=threshold,
			num_trailing_blanks=1,
			provider="cpu"
		)
		self.stream = self.spotter.create_stream()

	def accept(self, audio_data, sample_rate):
		samples = np.frombuffer(audio_data, dtype=np.int16).astype(np.float32)
		samples /= 32768.0
		self.stream.accept_waveform(sample_rate, samples)
		detected = []
		while self.spotter.is_ready(self.stream):
			self.spotter.decode_stream(self.stream)
			result = self.spotter.get_result(self.stream)
			if result:
				phrase = normalize_phrase(result)
				mapped = self.keyword_map.get(phrase)
				if mapped:
					detected.append(mapped)
					self.spotter.reset_stream(self.stream)
		return detected
