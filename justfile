set shell := ["bash", "-euo", "pipefail", "-c"]

spina_bin := if path_exists("../../spina/main/bin/spina.mjs") == "true" {
    "node ../../spina/main/bin/spina.mjs"
} else if path_exists("../../../spina/main/bin/spina.mjs") == "true" {
    "node ../../../spina/main/bin/spina.mjs"
} else {
    "spina"
}

default: core-check

core-fmt:
    ./scripts/core-dev.sh fmt

core-clippy:
    ./scripts/core-dev.sh clippy

core-test:
    ./scripts/core-dev.sh test

core-deny:
    ./scripts/core-dev.sh deny

core-audit:
    ./scripts/core-dev.sh audit

core-check:
    ./scripts/core-dev.sh check

core-abi:
    ./scripts/core-dev.sh abi

spina-gen:
    {{spina_bin}} gen --dir .

spina-check:
    {{spina_bin}} gen --check --dir .
    {{spina_bin}} abi verify --strict-platforms --dir .
    {{spina_bin}} check --mode pr --dir .

gate: core-check spina-check
