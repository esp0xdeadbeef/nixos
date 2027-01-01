#!/usr/bin/env bash
# Remove expired Galene meeting rooms once their recording retention passed.
# After "expires" Galene refuses new joins; the room file and recordings stay
# until expires + retention so recordings and transcripts remain downloadable.
set -euo pipefail

groups_dir="${MEET_GROUPS_DIR:?}"
recordings_dir="${MEET_RECORDINGS_DIR:?}"
data_dir="${MEET_DATA_DIR:?}"
retention_days="${MEET_RECORDING_RETENTION_DAYS:-30}"
retention_seconds=$((retention_days * 86400))

now="$(date -u +%s)"

for group_file in "$groups_dir"/*.json; do
  [ -e "$group_file" ] || continue
  name="$(basename "$group_file" .json)"
  [ -n "$name" ] || continue

  expires="$(jq -r '.expires // empty' "$group_file" 2>/dev/null || true)"
  [ -n "$expires" ] || continue

  expires_epoch="$(date -u -d "$expires" +%s 2>/dev/null || echo 0)"

  if [ "$now" -ge "$expires_epoch" ]; then
    rm -rf "${data_dir:?}/$name"
  fi

  if [ "$now" -ge "$((expires_epoch + retention_seconds))" ] \
    && { [ -e "$recordings_dir/$name/transcript.txt" ] || [ ! -d "$recordings_dir/$name" ]; }; then
    echo "removing expired room after retention: $name (expired $(date -u -d "@$expires_epoch" +%FT%TZ))"
    rm -f "$group_file" "$groups_dir/$name.ics"
    rm -rf "${recordings_dir:?}/$name"
    rm -rf "${data_dir:?}/$name"
  fi
done
