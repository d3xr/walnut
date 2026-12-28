.PHONY: sources verify test adapter project-check localization-check

DEVELOPER_DIR ?= /Applications/Xcode.app/Contents/Developer
export DEVELOPER_DIR

sources:
	python3 scripts/sources.py fetch

verify:
	python3 scripts/guard.py
	python3 scripts/sources.py verify

test: legal-check localization-check
	python3 scripts/guard.py
	python3 -m unittest discover -s scripts/tests
	swift test


localization-check:
	python3 scripts/check_localization.py


adapter:
	sh scripts/test_adapter.sh

project-check:
	python3 scripts/check_project.py



.PHONY: legal-check source-kit
legal-check:
	python3 scripts/legal.py --check

source-kit:
	python3 scripts/source_kit.py create
