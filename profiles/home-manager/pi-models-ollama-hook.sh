#!/usr/bin/env bash
# Trigger the user's pi-models-refresh service when ollama.service starts or
# stops. Best effort: when no user manager is running the 6h timer and the
# next activation still refresh models.json.
set -eu

user="${1:-}"
[ -n "$user" ] || exit 0

systemctl_bin="${PI_MODELS_SYSTEMCTL:-systemctl}"
runuser_bin="${PI_MODELS_RUNUSER:-runuser}"
id_bin="${PI_MODELS_ID:-id}"
uid="$("$id_bin" -u "$user" 2>/dev/null || true)"
runtime_dir="${PI_MODELS_RUNTIME_DIR:-/run/user/$uid}"

"$runuser_bin" -u "$user" -- env XDG_RUNTIME_DIR="$runtime_dir" \
  "$systemctl_bin" --user start pi-models-refresh.service >/dev/null 2>&1 || true
