#!/bin/sh
set -eu

bad=0

while IFS= read -r file; do
  case "$file" in
    *BattleBrothers.exe|*steam_api.dll|*/data_*.dat|*.rar|*.7z|*.dmg)
      echo "Blocked game or generated file is tracked: $file" >&2
      bad=1
      ;;
  esac

  if [ -f "$file" ] && /usr/bin/file "$file" | /usr/bin/grep -q 'PE32'; then
    echo "Blocked Windows executable is tracked: $file" >&2
    bad=1
  fi
done <<EOF
$(git ls-files)
EOF

if [ "$bad" -ne 0 ]; then
  exit 1
fi
