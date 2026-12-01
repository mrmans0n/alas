#!/usr/bin/env bash
set -euo pipefail
node "$(dirname "$0")/test-visual-aid.js"
node "$(dirname "$0")/test-artifacts.js"
