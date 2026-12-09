.PHONY: build-macos build-macos-universal dmg test lint format clean

build-macos:
	bash macos/build.sh

build-macos-universal:
	bash macos/build.sh --universal --dmg --zip

test:
	PYTHONPATH=src python3 -m pytest

lint:
	ruff check src tests

format:
	ruff format src tests

clean:
	rm -rf dist build .camdeck-build .camera-control .pytest_cache .ruff_cache
	find . -type d -name "__pycache__" -exec rm -rf {} +
