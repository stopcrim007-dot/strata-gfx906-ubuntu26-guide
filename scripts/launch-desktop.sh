#!/usr/bin/env bash
export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
mkdir -p "$HOME/.hermes/logs"
exec setsid -f "$HOME/.hermes/hermes-agent/apps/desktop/release/linux-unpacked/Hermes" \
  --no-sandbox "$@" >"$HOME/.hermes/logs/desktop-launch.log" 2>&1
