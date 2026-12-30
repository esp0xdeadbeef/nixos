#!/usr/bin/env bash
# Transcribe completed Galene recordings and rebuild one transcript per room.
set -euo pipefail

recordings_dir="${MEET_RECORDINGS_DIR:?}"
model="${MEET_TRANSCRIBE_MODEL:?}"
language="${MEET_TRANSCRIBE_LANGUAGE:-auto}"
threads="${MEET_TRANSCRIBE_THREADS:-4}"

[ -d "$recordings_dir" ] || exit 0

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

find "$recordings_dir" -mindepth 2 -maxdepth 2 -type f \
  \( -name '*.webm' -o -name '*.mkv' \) -print0 |
while IFS= read -r -d '' recording; do
  transcript="${recording%.*}.txt"
  [ -e "$transcript" ] && continue
  # Galene keeps the file open until the participant's recording is closed.
  if fuser -s "$recording" 2>/dev/null; then
    continue
  fi

  work="$tmp_dir/work"
  rm -rf "$work"
  mkdir -p "$work"
  if ! ffmpeg -nostdin -loglevel error -y -i "$recording" \
      -vn -ac 1 -ar 16000 -c:a pcm_s16le "$work/audio.wav"; then
    echo "ffmpeg failed: $recording" >&2
    continue
  fi
  if ! whisper-cli -m "$model" -f "$work/audio.wav" -l "$language" \
      -t "$threads" -np -otxt -of "$work/transcript" >/dev/null 2>&1; then
    echo "whisper-cli failed: $recording" >&2
    continue
  fi
  if [ ! -f "$work/transcript.txt" ]; then
    echo "whisper-cli produced no transcript: $recording" >&2
    continue
  fi
  install -m 0600 "$work/transcript.txt" "$transcript"
done

# Rebuild the per-room combined transcript from the finished per-file texts.
for room_dir in "$recordings_dir"/*/; do
  [ -d "$room_dir" ] || continue
  combined="${room_dir}transcript.txt"
  room_tmp="$tmp_dir/combined.txt"
  : > "$room_tmp"
  has_transcript=false
  for txt in "$room_dir"/*.txt; do
    [ -e "$txt" ] || continue
    [ "$txt" = "$combined" ] && continue
    has_transcript=true
    name="$(basename "$txt" .txt)"
    {
      printf '=== %s ===\n' "$name"
      cat "$txt"
      printf '\n\n'
    } >> "$room_tmp"
  done
  if [ "$has_transcript" = true ] && ! cmp -s "$room_tmp" "$combined"; then
    install -m 0600 "$room_tmp" "$combined"
  fi
done
