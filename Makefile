# Offline checks. No installation, account access or network sign-in.
SHELL := /bin/bash
VENV := $(HOME)/Library/Application Support/ChatGPT Switcher/venv/bin/python3
PYTHON ?= $(shell if test -x "$(VENV)"; then printf '%s' "$(VENV)"; else command -v python3; fi)
ARCH := $(shell uname -m)

.PHONY: check test typecheck

check: test typecheck

test:
	@"$(PYTHON)" -c 'import sys; assert sys.version_info >= (3, 10), "Python 3.10+ required"'
	@"$(PYTHON)" -B -m unittest discover -s tests
	@set -e; for test in tests/verify_*.py; do "$(PYTHON)" -B "$$test"; done

typecheck:
	@bash -n Install.command
	@/usr/bin/plutil -lint src/Info.plist
	@xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 -typecheck \
		-sdk "$$(xcrun --sdk macosx --show-sdk-path)" -target "$(ARCH)-apple-macosx14.0" src/Switcher.swift
