#!/usr/bin/env bash
# End-to-end test: real imapsync, real gpg, real launcher, against three
# throwaway Dovecot servers (generic source, fake Dutch Gmail, cPanel-like
# destination).
#
#   test/run.sh                                   # builds mailmigrate:test first
#   MAILMIGRATE_IMAGE=mailmigrate:dev test/run.sh # use an existing image (CI)
#   DOCKER="sudo docker" test/run.sh
#
# Written for bash 3.2 too (macOS /bin/bash): no associative arrays, no ${x,,}.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
cd "$ROOT"
DOCKER=${DOCKER:-docker}
read -r -a DOCKER_CMD <<<"$DOCKER"
IMAGE=${MAILMIGRATE_IMAGE:-mailmigrate:test}
NETWORK=mailmigrate-test
# Inside the repo (gitignored) rather than mktemp: Docker Desktop on macOS can
# always bind-mount the project directory.
WORK=$ROOT/test/.work
export MM_WORK=$WORK
MIGDIR=$WORK/migrations/e2e
MIGFILE=$MIGDIR/e2e.yaml
TRANSCRIPT=$WORK/transcript.log

docker_() { "${DOCKER_CMD[@]}" "$@"; }
compose() { docker_ compose -p mailmigrate-test -f "$ROOT/test/compose.yaml" "$@"; }

step() { printf '\n=== %s\n' "$*"; }
pass() { printf 'PASS: %s\n' "$*"; }
fail() {
  printf 'FAIL: %s\n' "$*" >&2
  printf '(work dir kept for inspection: %s)\n' "$WORK" >&2
  KEEP_WORK=1
  exit 1
}

KEEP_WORK=0
cleanup() {
  compose down -v --remove-orphans >/dev/null 2>&1 || true
  local c
  for c in $(docker_ ps -a --format '{{.Names}}' | grep '^mailmigrate-e2e' || true); do
    docker_ rm -f "$c" >/dev/null 2>&1 || true
  done
  ((KEEP_WORK)) || rm -rf "$WORK"
}
trap cleanup EXIT

# Runs the launcher the way an operator would, with test hooks for the image,
# network and defaults. stdin is passed through (passphrase, passwords).
mm() {
  local rc=0
  # Not piped through tee: the exit code would get lost in the pipeline.
  DOCKER=$DOCKER MAILMIGRATE_IMAGE=$IMAGE MAILMIGRATE_NETWORK=$NETWORK \
    MAILMIGRATE_DEFAULTS=$WORK/defaults.yaml "$ROOT/mailmigrate" "$@" >"$WORK/last.out" 2>&1 || rc=$?
  { printf '\n$ mailmigrate %s   (exit %s)\n' "$*" "$rc"; cat "$WORK/last.out"; } | tee -a "$TRANSCRIPT"
  return "$rc"
}

# Test helper inside the image under test (it has Mail::IMAPClient). The test
# passwords go via -e: throwaway servers, and the helper is not the tool.
imap() {
  local pw=$1
  shift
  docker_ run --rm --network "$NETWORK" -e "IMAP_PASSWORD=$pw" -v "$ROOT/test:/t:ro" \
    --entrypoint perl "$IMAGE" /t/imap-tool.pl "$@"
}

# yq from the image, so the host needs nothing but bash and docker.
jsonq() { docker_ run --rm -i --entrypoint yq "$IMAGE" -p=json -r "$2" - <"$1"; }

wait_finished() {
  local c=mailmigrate-e2e-$1 i
  for ((i = 0; i < 300; i++)); do
    docker_ container inspect "$c" >/dev/null 2>&1 || return 0
    sleep 1
  done
  fail "$c still running after 300s"
}

# Dovecot logs every login attempt (auth_verbose, see dovecot/test.conf).
imap_log_lines() { sleep 1; compose logs --no-color 2>/dev/null | grep -c 'imap-login' || true; }

expect_counts() {
  local pw=$1 user=$2 expected=$3 actual
  actual=$(imap "$pw" counts dst 31993 "$user")
  if [[ $actual != "$expected" ]]; then
    printf 'expected:\n%s\nactual:\n%s\n' "$expected" "$actual" >&2
    diff <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") >&2 || true
    fail "folder counts for $user"
  fi
  pass "folder counts for $user"
}

expect_out() {
  grep -qF -- "$1" "$WORK/last.out" || { cat "$WORK/last.out" >&2; fail "output lacks: $1"; }
}

state() { jsonq "$MIGDIR/state/$1/$2.json" "$3"; }

rand() { od -An -N12 -tx1 /dev/urandom | tr -d ' \n'; }

# --- setup ------------------------------------------------------------------------

step "setup"
rm -rf "$WORK"
mkdir -p "$MIGDIR"
if [[ -z ${MAILMIGRATE_IMAGE:-} ]]; then
  docker_ build -t "$IMAGE" "$ROOT"
fi
docker_ image inspect "$IMAGE" >/dev/null || fail "image $IMAGE not found"

# Random secrets per run; special characters check quoting in the YAML
# secrets document and the passfiles. No ':' (Dovecot's passwd-file separator),
# no spaces in the Gmail one (the tool strips spaces from Gmail app passwords).
PASSPHRASE="e2e pass $(rand) \"q\" \\ \$x"
PW_ALICE_SRC="a-$(rand)-\"q'\$#\\x"
PW_ALICE_DST="ad-$(rand)!%&"
PW_CAROL_SRC="$(rand)"
PW_CAROL_DST="cd-$(rand)"
PW_DAVE_DST="dd-$(rand)"
printf 'alice@src.test:{PLAIN}%s::::::\n' "$PW_ALICE_SRC" >"$WORK/users-src"
printf 'carol@gmail.test:{PLAIN}%s::::::\n' "$PW_CAROL_SRC" >"$WORK/users-gmail"
printf '%s:{PLAIN}%s::::::\n' alice@dst.test "$PW_ALICE_DST" carol@dst.test "$PW_CAROL_DST" \
  dave@dst.test "$PW_DAVE_DST" >"$WORK/users-dst"
chmod 644 "$WORK"/users-*

cat >"$WORK/defaults.yaml" <<'EOF'
defaults:
  destination: {host: dst, port: 31993, security: ssl, tls_verify: false}
  options:
    parallel: 2
    exclude: ["^Spam$", "^Junk$"]
  delta: {maxage_days: 14}
EOF
cat >"$MIGFILE" <<'EOF'
version: 1
name: e2e
note: "end-to-end test"
defaults:
  source: {port: 31993, tls_verify: false}   # self-signed test certificates
mailboxes:
  - source_user: alice@src.test
    dest_user: alice@dst.test
    source: {host: src}
    options:
      exclude: ["^Junk$"]
      # Slows the 5 MiB message down enough to inspect the running container.
      extra_args: ["--maxbytespersecond", "1000000"]
  - source_user: carol@gmail.test
    dest_user: carol@dst.test
    source: {host: gmail, preset: gmail}
EOF
cp "$MIGFILE" "$WORK/e2e.yaml.orig"

compose up -d --quiet-pull
for ((i = 0; ; i++)); do
  imap "$PW_ALICE_DST" counts dst 31993 alice@dst.test >/dev/null 2>&1 && break
  ((i < 30)) || fail "test IMAP servers did not come up"
  sleep 1
done
imap "$PW_ALICE_SRC" seed-generic src 31993 alice@src.test
imap "$PW_CAROL_SRC" seed-gmail gmail 31993 carol@gmail.test
pass "servers up and seeded"

# --- secrets ---------------------------------------------------------------------

step "refuse to run without secrets"
before=$(imap_log_lines)
printf '%s\n' "$PASSPHRASE" | mm check "$MIGFILE" && fail "check ran without a secrets file"
expect_out "no secrets file"
[[ $(imap_log_lines) == "$before" ]] || fail "IMAP was contacted without secrets"
pass "no secrets file: refused, no IMAP connection"

step "secrets"
printf '%s\n' "$PASSPHRASE" "$PASSPHRASE" "$PW_ALICE_SRC" "$PW_ALICE_DST" "$PW_CAROL_SRC" "$PW_CAROL_DST" |
  mm secrets "$MIGFILE" || fail "secrets"
[[ -f $MIGDIR/e2e.secrets.gpg ]] || fail "no secrets file written"
pass "secrets stored"

# --- check -----------------------------------------------------------------------

step "check"
before=$(imap_log_lines)
printf '%s\n' "$PASSPHRASE" | mm check "$MIGFILE" || { cat "$WORK/last.out"; fail "check"; }
grep -E '^alice@src\.test +ok +ok ' "$WORK/last.out" >/dev/null || fail "check row alice"
grep -E '^carol@gmail\.test +ok +ok .*Alle berichten' "$WORK/last.out" >/dev/null || fail "check row carol"
expect_out "Gmail: large mailboxes take long"
after=$(imap_log_lines)
((after > before)) || fail "check did not show up in the Dovecot logs (log assertion would be meaningless)"
pass "check: both logins ok, Gmail All Mail detected"

step "wrong passphrase fails before any IMAP connection"
before=$(imap_log_lines)
printf 'not-the-passphrase\n' | mm check "$MIGFILE" && fail "check accepted a wrong passphrase"
expect_out "wrong passphrase"
printf 'not-the-passphrase\n' | mm initial "$MIGFILE" && fail "initial accepted a wrong passphrase"
expect_out "wrong passphrase"
wait_finished initial
[[ $(imap_log_lines) == "$before" ]] || fail "a wrong passphrase still reached an IMAP server"
[[ ! -e $MIGDIR/state/initial ]] || [[ -z $(ls -A "$MIGDIR/state/initial") ]] || fail "state written after a wrong passphrase"
pass "wrong passphrase: refused for check and initial, no IMAP connection"

step "missing secret for one mailbox is refused"
printf '  - source_user: bob@src.test\n    source: {host: src}\n' >>"$MIGFILE"
before=$(imap_log_lines)
printf '%s\n' "$PASSPHRASE" | mm initial "$MIGFILE" && fail "initial ran with a missing secret"
expect_out "no (complete) passwords for: bob@src.test"
wait_finished initial
[[ $(imap_log_lines) == "$before" ]] || fail "IMAP was contacted despite a missing secret"
cp "$WORK/e2e.yaml.orig" "$MIGFILE"
pass "missing secret: refused, no IMAP connection"

# --- initial ---------------------------------------------------------------------

step "initial (detached)"
printf '%s\n' "$PASSPHRASE" | mm initial "$MIGFILE" || { cat "$WORK/last.out"; fail "initial did not start"; }
expect_out "Started mailmigrate-e2e-initial"
# Capture what `docker inspect`, ps and /proc show while it runs: none of it
# may contain a password or the passphrase.
docker_ inspect mailmigrate-e2e-initial >"$WORK/inspect.json" 2>&1 ||
  fail "initial finished before it could be inspected"
# shellcheck disable=SC2016 # expanded by the container's sh, not here
docker_ exec mailmigrate-e2e-initial sh -c \
  'for p in /proc/[0-9]*; do tr "\0" " " <"$p/cmdline"; echo; tr "\0" "\n" <"$p/environ"; done' \
  >"$WORK/proc.txt" 2>/dev/null || true
grep -q imapsync "$WORK/proc.txt" || fail "no imapsync process seen in the running container"
mm status "$MIGFILE" >/dev/null
grep -E '^alice@src\.test +initial +running' "$WORK/last.out" >/dev/null || fail "status does not show running"
pass "running; status shows it"
wait_finished initial
mm status "$MIGFILE"
for u in alice@src.test carol@gmail.test; do
  [[ $(state initial "$u" .status) == ok ]] || fail "$u initial status: $(state initial "$u" .status)"
done
[[ $(state initial alice@src.test .stats_best_effort.transferred) == 279 ]] || fail "alice transferred"
[[ $(state initial carol@gmail.test .stats_best_effort.transferred) == 143 ]] || fail "carol transferred"
pass "initial ok for both mailboxes"

ALICE_INITIAL=$(printf '%s\n' \
  $'INBOX\t101' $'INBOX.Archief\t20' $'INBOX.Archief.Offertes 2024\t60' $'INBOX.Archive\t0' \
  $'INBOX.Drafts\t3' $'INBOX.Junk\t0' $'INBOX.Projecten\t0' $'INBOX.Projecten.Klant A\t0' \
  $'INBOX.Projecten.Klant A.2025\t25' $'INBOX.Sent\t40' $'INBOX.Trash\t0' $'INBOX.Één\t30')
# One copy per message: INBOX first, then Sent, labels, All Mail last with only
# what had no other label. No Spam, Starred or Important folders.
CAROL_INITIAL=$(printf '%s\n' \
  $'INBOX\t55' $'INBOX.Alle berichten\t23' $'INBOX.Archive\t0' $'INBOX.Drafts\t0' \
  $'INBOX.Facturen\t30' $'INBOX.Junk\t0' $'INBOX.Sent\t20' $'INBOX.Trash\t3' $'INBOX.zakelijk\t12')
expect_counts "$PW_ALICE_DST" alice@dst.test "$ALICE_INITIAL"
expect_counts "$PW_CAROL_DST" carol@dst.test "$CAROL_INITIAL"

step "second initial transfers nothing"
printf '%s\n' "$PASSPHRASE" | mm initial "$MIGFILE" || fail "second initial did not start"
wait_finished initial
for u in alice@src.test carol@gmail.test; do
  [[ $(state initial "$u" .status) == ok ]] || fail "$u second initial status"
  [[ $(state initial "$u" .stats_best_effort.transferred) == 0 ]] ||
    fail "$u second initial transferred $(state initial "$u" .stats_best_effort.transferred)"
done
[[ -n $(ls "$MIGDIR"/logs/initial/alice@src.test.*.log 2>/dev/null) ]] || fail "previous log not kept"
expect_counts "$PW_ALICE_DST" alice@dst.test "$ALICE_INITIAL"
expect_counts "$PW_CAROL_DST" carol@dst.test "$CAROL_INITIAL"
pass "idempotent"

# --- delta -----------------------------------------------------------------------

step "delta"
imap "$PW_ALICE_SRC" delta-generic src 31993 alice@src.test
imap "$PW_CAROL_SRC" delta-gmail gmail 31993 carol@gmail.test
printf '%s\n' "$PASSPHRASE" | mm delta "$MIGFILE" || fail "delta did not start"
wait_finished delta
mm status "$MIGFILE"
[[ $(state delta alice@src.test .stats_best_effort.transferred) == 7 ]] || fail "alice delta transferred"
[[ $(state delta carol@gmail.test .stats_best_effort.transferred) == 3 ]] || fail "carol delta transferred"
# +5 INBOX, +2 Één; the 60-day-old Archief message is outside maxage_days.
expect_counts "$PW_ALICE_DST" alice@dst.test "$(printf '%s\n' "$ALICE_INITIAL" |
  sed -e $'s/^INBOX\t101$/INBOX\t106/' -e $'s/^INBOX.Één\t30$/INBOX.Één\t32/')"
# +3 INBOX; their All Mail copies are cross-duplicates and skipped.
expect_counts "$PW_CAROL_DST" carol@dst.test "$(printf '%s\n' "$CAROL_INITIAL" | sed $'s/^INBOX\t55$/INBOX\t58/')"
pass "delta"

# --- TLS verification --------------------------------------------------------------

step "tls_verify (default on) rejects the self-signed certificate"
mkdir -p "$WORK/migrations/e2e-tls"
cat >"$WORK/migrations/e2e-tls/e2e-tls.yaml" <<'EOF'
version: 1
name: e2e-tls
defaults:
  source: {host: src, port: 31993}
mailboxes:
  - source_user: alice@src.test
    dest_user: dave@dst.test
EOF
printf '%s\n' "$PASSPHRASE" "$PASSPHRASE" "$PW_ALICE_SRC" "$PW_DAVE_DST" |
  mm secrets "$WORK/migrations/e2e-tls/e2e-tls.yaml" || fail "secrets e2e-tls"
printf '%s\n' "$PASSPHRASE" | mm check "$WORK/migrations/e2e-tls/e2e-tls.yaml" && fail "check passed with an unverifiable certificate"
grep -E '^alice@src\.test +CONN-FAIL ' "$WORK/last.out" >/dev/null || fail "expected CONN-FAIL for the source"
pass "unverifiable certificate refused"

# --- leaks -------------------------------------------------------------------------

step "no password or passphrase in logs, state, YAML, docker inspect or /proc"
printf '%s\n' "$PASSPHRASE" "$PW_ALICE_SRC" "$PW_ALICE_DST" "$PW_CAROL_SRC" "$PW_CAROL_DST" "$PW_DAVE_DST" \
  >"$WORK/secrets.patterns"
if grep -rFa -l -f "$WORK/secrets.patterns" "$WORK/migrations" "$WORK/inspect.json" "$WORK/proc.txt" "$TRANSCRIPT"; then
  fail "a secret leaked into the files listed above"
fi
pass "no leaks in $(find "$WORK/migrations" -type f | wc -l | tr -d ' ') files + inspect + /proc + transcript"

# --- purge -------------------------------------------------------------------------

step "purge"
printf 'wrong\n' | mm purge "$MIGFILE" && fail "purge without confirmation"
[[ -f $MIGFILE ]] || fail "purge deleted without confirmation"
printf 'e2e\n' | mm purge "$MIGFILE" || fail "purge"
[[ ! -e $MIGDIR ]] || fail "migration dir still exists after purge"
pass "purge"

printf '\nALL TESTS PASSED\n'
