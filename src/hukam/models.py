"""Optional Sherpa-ONNX keyword-spotting model management."""

import argparse
import importlib.util
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path

MODEL_NAME = "sherpa-onnx-kws-zipformer-gigaspeech-3.3M-2024-01-01"
MODEL_URL = (
	"https://github.com/k2-fsa/sherpa-onnx/releases/download/kws-models/"
	+ MODEL_NAME + ".tar.bz2"
)
MODEL_FILES = (
	"tokens.txt",
	"bpe.model",
	"encoder-epoch-12-avg-2-chunk-16-left-64.int8.onnx",
	"decoder-epoch-12-avg-2-chunk-16-left-64.int8.onnx",
	"joiner-epoch-12-avg-2-chunk-16-left-64.int8.onnx",
)


def model_path(root):
	return Path(root).resolve() / "model" / MODEL_NAME


def model_is_installed(root):
	path = model_path(root)
	return all((path / name).is_file() for name in MODEL_FILES)


def install_runtime(root):
	root = Path(root).resolve()
	print("Installing the optional Sherpa-ONNX runtime...", flush=True)
	subprocess.run(
		[sys.executable, "-m", "pip", "install", ".[sherpa]"],
		cwd=root,
		check=True
	)
	if importlib.util.find_spec("numpy") is None:
		raise RuntimeError("NumPy did not install correctly. Retry the Sherpa download from the GUI.")
	if importlib.util.find_spec("click") is None:
		raise RuntimeError("The Sherpa command-line dependency click did not install correctly. Retry the Sherpa download from the GUI.")
	if importlib.util.find_spec("sentencepiece") is None:
		raise RuntimeError("The Sherpa BPE dependency sentencepiece did not install correctly. Retry the Sherpa download from the GUI.")
	if importlib.util.find_spec("pypinyin") is None:
		raise RuntimeError("The Sherpa text conversion dependency pypinyin did not install correctly. Retry the Sherpa download from the GUI.")
	if importlib.util.find_spec("sherpa_onnx") is None:
		raise RuntimeError("Sherpa-ONNX did not install correctly.")
	if not Path(sys.executable).with_name("sherpa-onnx-cli").is_file():
		raise RuntimeError("The Sherpa-ONNX command-line tools did not install correctly.")
	print("Sherpa-ONNX runtime installed.", flush=True)


def download_model(root):
	root = Path(root).resolve()
	destination = model_path(root)
	if model_is_installed(root):
		print("Sherpa-ONNX model is already installed.", flush=True)
		return destination

	model_dir = destination.parent
	model_dir.mkdir(parents=True, exist_ok=True)
	archive = model_dir / (MODEL_NAME + ".tar.bz2.part")
	staging = model_dir / (MODEL_NAME + ".extracting")
	try:
		print("Downloading the English Sherpa-ONNX keyword model...", flush=True)
		request = urllib.request.Request(
			MODEL_URL,
			headers={"User-Agent": "Hukam model manager"}
		)
		with urllib.request.urlopen(request, timeout=30) as response:
			total = int(response.headers.get("Content-Length", "0") or 0)
			received = 0
			with archive.open("wb") as output:
				while True:
					chunk = response.read(1024 * 1024)
					if not chunk:
						break
					output.write(chunk)
					received += len(chunk)
					if total:
						print(
							f"Download: {received * 100 // total}%",
							flush=True
						)
		print("Extracting model...", flush=True)
		if staging.exists():
			shutil.rmtree(staging)
		staging.mkdir()
		with tarfile.open(archive, "r:bz2") as bundle:
			members = bundle.getmembers()
			for member in members:
				member_path = Path(member.name)
				if (
					member_path.is_absolute()
					or ".." in member_path.parts
					or not member_path.parts
					or member_path.parts[0] != MODEL_NAME
					or member.issym()
					or member.islnk()
					or not (member.isfile() or member.isdir())
				):
					raise RuntimeError("The model archive contains an unsafe path or file type.")
			bundle.extractall(staging)
		extracted = staging / MODEL_NAME
		if not extracted.is_dir() or not all(
			(extracted / name).is_file() for name in MODEL_FILES
		):
			raise RuntimeError("The downloaded archive is missing required model files.")
		if destination.exists():
			shutil.rmtree(destination)
		extracted.replace(destination)
		print("Sherpa-ONNX model installed.", flush=True)
		return destination
	finally:
		archive.unlink(missing_ok=True)
		if staging.exists():
			shutil.rmtree(staging)


def verify_phrase_preparation(root):
	root = Path(root).resolve()
	model_dir = model_path(root)
	cli_path = Path(sys.executable).with_name("sherpa-onnx-cli")
	with tempfile.TemporaryDirectory(prefix="hukam-sherpa-check-") as temp_dir:
		raw_path = Path(temp_dir) / "verify.txt"
		output_path = Path(temp_dir) / "verify.tokens"
		raw_path.write_text("HELLO HUKAM @HUKAM_VERIFY\n", encoding="utf-8")
		try:
			subprocess.run(
				[
					str(cli_path), "text2token",
					"--tokens", str(model_dir / "tokens.txt"),
					"--tokens-type", "bpe",
					"--bpe-model", str(model_dir / "bpe.model"),
					str(raw_path), str(output_path)
				],
				check=True,
				capture_output=True,
				text=True,
				timeout=30
			)
		except subprocess.CalledProcessError as error:
			detail = (error.stderr or error.stdout or "").strip()
			raise RuntimeError("Sherpa phrase-preparation verification failed: " + detail) from error
		if not output_path.is_file() or not output_path.stat().st_size:
			raise RuntimeError("Sherpa phrase-preparation verification produced no token output.")
	print("Sherpa command-phrase preparation verified.", flush=True)


def install(root):
	install_runtime(root)
	download_model(root)
	verify_phrase_preparation(root)


def find_root():
	override = os.environ.get("HUKAM_ROOT")
	if override:
		return Path(override).expanduser().resolve()
	current = Path.cwd().resolve()
	if (current / "config" / "config.example.json").is_file():
		return current
	for parent in Path(__file__).resolve().parents:
		if (parent / "config" / "config.example.json").is_file():
			return parent
	raise RuntimeError("Cannot locate Hukam's installation directory. Run the GUI from its installed launcher.")


def main():
	parser = argparse.ArgumentParser(description="Manage optional Hukam recognition models.")
	parser.add_argument("action", choices=("install-sherpa", "verify-sherpa"),)
	args = parser.parse_args()
	root = find_root()
	try:
		if args.action == "install-sherpa":
			install(root)
		elif args.action == "verify-sherpa":
			install_runtime(root)
			if not model_is_installed(root):
				raise RuntimeError("The Sherpa model is not installed.")
			verify_phrase_preparation(root)
	except (OSError, RuntimeError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
		print(f"ERROR: {error}", file=sys.stderr)
		return 1
	return 0


if __name__ == "__main__":
	raise SystemExit(main())
