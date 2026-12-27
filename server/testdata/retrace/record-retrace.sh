#!/usr/bin/env bash
# Records what R8's retrace (the Android SDK's cmdline-tools) answers for each
# case of cases/: its stack.txt, an obfuscated stack trace, retraced with its
# mapping.txt into retraced.txt. stacksRetraceAsR8RetraceDoes compares
# Retrace with them. Run it again when a case is added or changed. The files are
# replaced once every case is asked: where a step fails, they stay as they were.
set -euo pipefail
cd "$(dirname "$0")"
retrace=${ANDROID_HOME:?the Android SDK}/cmdline-tools/latest/bin/retrace
# one that is missing or fails leaves no version, which is refused below. What Java warns of on stderr is no part of it
if said=$("$retrace" --version); then
  version=${said%% (*}
else
  version=
fi
[ -n "$version" ] ||
  { echo "record-retrace.sh: no version read from $retrace --version, which printed on stdout '$said', with its errors above: sdkmanager --install \"cmdline-tools;latest\"" >&2; exit 1; }
work=$(mktemp -d ./recording.XXXXXX)
trap 'rm -rf "$work"' EXIT
given=$work/given errors=$work/errors
recorded=0 refused=0
for dir in cases/*/; do
  answer=$work/$(basename "$dir").txt
  # retrace reads what R8 says of outlines, synthesized methods and frames to
  # rewrite only from a mapping that declares its version, as every mapping R8
  # writes does; a case's mapping that declares none is given one
  if grep -q '"com.android.tools.r8.mapping"' "$dir/mapping.txt"; then
    cp "$dir/mapping.txt" "$given"
  else
    { printf '# {"id":"com.android.tools.r8.mapping","version":"2.2"}\n'; cat "$dir/mapping.txt"; } >"$given"
  fi
  # retrace refuses a mapping file its parser does not take: no answer then, and the test leaves the case out
  if "$retrace" --quiet "$given" "$dir/stack.txt" >"$answer" 2>"$errors"; then
    recorded=$((recorded + 1))
  else
    rm "$answer"
    refused=$((refused + 1))
    echo "retrace refused ${dir%/}, which keeps no retraced.txt:" >&2
    cat "$errors" >&2
  fi
done
[ "$recorded" -gt 0 ] || { echo "record-retrace.sh: retrace refused every case, so none is written: mend what it says above" >&2; exit 1; }
for dir in cases/*/; do
  answer=$work/$(basename "$dir").txt
  if [ -e "$answer" ]; then mv "$answer" "$dir/retraced.txt"; else rm -f "$dir/retraced.txt"; fi
done
echo "$version" >retrace-version.txt
echo "wrote retrace-version.txt and cases/*/retraced.txt by $version: $recorded cases recorded, $refused refused"
