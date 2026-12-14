SWIFT ?= swift
BUILD_CONFIGURATION ?= release
PREFIX ?=
VERSION ?=
export BUILD_CONFIGURATION VERSION

.PHONY: build test stage install package lint
build:
	$(SWIFT) build -c $(BUILD_CONFIGURATION) --product compose

test:
	$(SWIFT) test
	./scripts/test-install.sh
	./scripts/test-mise.sh
	./scripts/test-homebrew.sh
	./scripts/test-release.sh

stage: build
	./scripts/stage.sh

install: stage
	./scripts/install.sh $(if $(PREFIX),--prefix "$(PREFIX)",)

package: stage
	./scripts/package.sh

lint:
	$(SWIFT) format lint --strict --recursive Sources Tests Package.swift
	for script in scripts/*.sh; do bash -n "$$script"; done
	sh -n machine-image/container-compose-idle-shutdown
