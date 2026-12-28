#!/bin/bash
# Writes prompts/rendered/ (the complete text each kind of session gets, #507) from the Markdown in
# prompts/. Run it after editing a prompt or a tool's description, and commit what it changes.
set -euo pipefail
cd "$(dirname "$0")/.."
YMUX_RENDER_PROMPTS=1 swift test --filter PromptFilesTests
git status --short -- prompts
