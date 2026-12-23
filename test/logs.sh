#!/usr/bin/env bash
# Run from the repository root with bash test/logs.sh. No Docker daemon required.
set -eu
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/demo/logs/"{initial,delta,delta-dry,check}
file="$work/demo/demo.yaml"
touch "$file"
export DOCKER="$work/docker" PATH="$work:$PATH"
cat >"$DOCKER" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  ps) if [[ $MODE != idle ]]; then echo mailmigrate-demo-delta; fi ;;
  inspect) printf '%s\n' run demo delta "$MODE" ;;
  *) exit 1 ;;
esac
STUB
cat >"$work/tail" <<'STUB'
#!/usr/bin/env bash
echo "${!#}"
STUB
chmod +x "$DOCKER" "$work/tail"

touch "$work/demo/logs/initial/alice.log"
# A queued mailbox has no delta log yet. Follow its future path, not initial.
for mode in --only-failed --dry; do
  phase=delta
  [[ $mode != --dry ]] || phase=delta-dry
  output=$(MODE="$mode" bash mailmigrate logs "$file" alice)
  [[ $output == *"/logs/$phase/alice.log" ]] || { echo "Unexpected log: $output"; exit 1; }
done

output=$(MODE=idle bash mailmigrate logs "$file" alice)
[[ $output == *"/logs/initial/alice.log" ]] || { echo "Unexpected idle log: $output"; exit 1; }
