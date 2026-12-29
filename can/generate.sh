#!/bin/sh
# Regenerate rfr_can.{c,h} from rfr.dbc into each project's Core/ folder.
# Needs uv (https://docs.astral.sh/uv/). Do not edit the generated files by hand.
set -eu
cd "$(dirname "$0")"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
uvx --from cantools cantools generate_c_source \
  --database-name rfr_can --no-floating-point-numbers -o "$out" rfr.dbc
for project in ../precharge-c ../rfr26-tempSensor; do
  cp "$out/rfr_can.c" "$project/Core/Src/rfr_can.c"
  cp "$out/rfr_can.h" "$project/Core/Inc/rfr_can.h"
done
