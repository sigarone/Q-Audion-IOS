#!/usr/bin/env bash
# Checks the voice bundle of this repo against its manifest. Usage: verify-voice-bundle.sh <expected sha256 of MANIFEST.sha256>
set -u
EXPECTED="${1:?expected manifest hash}"
RUNTIME=QAudionEngine/Sources/QAudionEngine/Resources/voice
KAT=QAudionEngine/Tests/QAudionEngineTests/Resources/voice-kat

ACTUAL=$(sha256sum "$RUNTIME/MANIFEST.sha256" | cut -d' ' -f1)
echo "expected $EXPECTED"
echo "actual   $ACTUAL"
if [ "$EXPECTED" != "$ACTUAL" ]; then
  echo "::error file=$RUNTIME/MANIFEST.sha256::MANIFEST.sha256 diverged from the canonical copy."
  exit 1
fi

fail=0
checked=0
skipped=0
# Entries of the manifest that are not copied into this repo (see the workflow header and VoiceBundleTests).
while read -r hash path; do
  case "$hash" in '#'*|'') continue ;; esac
  case "$path" in
    report.md|kat/README*|kat/inputs/*|kat/stage13_e2e/*) skipped=$((skipped + 1)); continue ;;
    kat/*) file="$KAT/${path#kat/}" ;;
    *) file="$RUNTIME/$path" ;;
  esac
  if [ ! -f "$file" ]; then
    echo "::error::missing $path"
    fail=1
    continue
  fi
  if [ "$(sha256sum "$file" | cut -d' ' -f1)" != "$hash" ]; then
    echo "::error::differs $path"
    fail=1
  fi
  checked=$((checked + 1))
done < "$RUNTIME/MANIFEST.sha256"
echo "checked $checked, skipped $skipped"

# No file in either folder that the manifest does not list (the manifest itself excepted).
listed=$(grep -v '^#' "$RUNTIME/MANIFEST.sha256" | awk '{print $2}')
for dir in "$RUNTIME" "$KAT"; do
  while IFS= read -r f; do
    rel="${f#"$dir"/}"
    if [ "$dir" = "$KAT" ]; then rel="kat/$rel"; fi
    if [ "$rel" = "MANIFEST.sha256" ]; then continue; fi
    if ! printf '%s\n' "$listed" | grep -qxF "$rel"; then
      echo "::error::not in the manifest: $rel"
      fail=1
    fi
  done < <(find "$dir" -type f)
done

if [ "$fail" != 0 ]; then exit 1; fi
echo "The voice bundle matches the manifest."
