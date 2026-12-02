#!/usr/bin/env bash
# runner.sh: everything that happens inside the mailmigrate container.
#
# Started by the host launcher (./mailmigrate); never run by hand.
#   runner.sh validate <name> [--phase initial|delta]
#   runner.sh secrets  <name> [--reset <user>]...
#   runner.sh check    <name>
#   runner.sh run      <name> <initial|delta> [--mailbox <user>]... [--only-failed] [--dry]
#   runner.sh status   <name> [--running <phase>]...
#   runner.sh receive-passphrase          (via `docker exec -i`, see below)
#
# Secrets rules this file is built around:
# - Passwords and the passphrase only live in bash variables (never exported,
#   so never in any process environment), in pipes, and in mode-600 passfiles
#   on the tmpfs /run/mm while one mailbox syncs.
# - They are only handled with bash builtins (read/printf) or sent through
#   stdin/pipes to yq and gpg, so they never show up in a process's argv.
# - No here-strings/heredocs for secrets: bash may back those with temp files.
# - Never `set -x` in this file.
set -euo pipefail
shopt -s nullglob
umask 077

readonly MIG=/migration
readonly RUNDIR=/run/mm
readonly PRESETS=/app/presets
readonly DEFAULTS_FILE=/etc/mailmigrate/defaults.yaml
# How long a detached run waits for the launcher to hand over the passphrase.
readonly PASSPHRASE_TIMEOUT=60
# gpg settings for the secrets file. OCB is an authenticated (AEAD) mode, so a
# modified file fails to decrypt instead of yielding garbage. s2k-count is the
# maximum iteration count: brute-forcing the passphrase from a stolen file or
# snapshot gets as expensive as gpg allows.
readonly GPG_BASE=(gpg --batch --quiet --no-tty --no-symkey-cache --pinentry-mode loopback --passphrase-fd 3)
readonly GPG_ENCRYPT=(--symmetric --cipher-algo AES256 --force-ocb
  --s2k-mode 3 --s2k-digest-algo SHA512 --s2k-count 65011712)
readonly MIN_PASSPHRASE_LEN=12
# Field separator for yq output parsed in bash (control characters are
# rejected in all YAML values, so it cannot occur in data).
readonly US=$'\x1f'

# imapsync exit codes, from the EXIT STATUS section of imapsync 2.314's docs.
exit_name() {
  case "$1" in
    0) echo EX_OK ;;
    1) echo EXIT_CATCH_ALL ;;
    6) echo EXIT_BY_SIGNAL ;;
    7) echo EXIT_BY_FILE ;;
    8) echo EXIT_PID_FILE_ERROR ;;
    10) echo EXIT_CONNECTION_FAILURE ;;
    12) echo EXIT_TLS_FAILURE ;;
    16) echo EXIT_AUTHENTICATION_FAILURE ;;
    21) echo EXIT_SUBFOLDER1_NO_EXISTS ;;
    64) echo EX_USAGE ;;
    66) echo EX_NOINPUT ;;
    69) echo EX_UNAVAILABLE ;;
    70) echo EX_SOFTWARE ;;
    101) echo EXIT_CONNECTION_FAILURE_HOST1 ;;
    102) echo EXIT_CONNECTION_FAILURE_HOST2 ;;
    111) echo EXIT_WITH_ERRORS ;;
    112) echo EXIT_WITH_ERRORS_MAX ;;
    113) echo EXIT_OVERQUOTA ;;
    114) echo EXIT_ERR_APPEND ;;
    115) echo EXIT_ERR_FETCH ;;
    116) echo EXIT_ERR_CREATE ;;
    117) echo EXIT_ERR_SELECT ;;
    118) echo EXIT_TRANSFER_EXCEEDED ;;
    119) echo EXIT_ERR_APPEND_VIRUS ;;
    120) echo EXIT_ERR_FLAGS ;;
    121) echo EXIT_ERR_SEARCH ;;
    161) echo EXIT_AUTHENTICATION_FAILURE_USER1 ;;
    162) echo EXIT_AUTHENTICATION_FAILURE_USER2 ;;
    *)
      # 128+N: imapsync was killed by signal N before it could exit itself
      # (bash reports it that way), e.g. 143 = SIGTERM from `stop`.
      if (($1 > 128 && $1 < 160)); then
        echo "SIG$(kill -l $(($1 - 128)) 2>/dev/null || echo $(($1 - 128)))"
      else
        echo "UNKNOWN_$1"
      fi
      ;;
  esac
}

# DIE_MSG lets cmd_run's EXIT trap tell a waiting launcher why the run stopped.
DIE_MSG=""
die() { DIE_MSG="$*"; printf 'error: %s\n' "$*" >&2; exit 1; }
warn() { printf 'warning: %s\n' "$*" >&2; }
now_epoch() { printf '%(%s)T' -1; }
now_iso() { TZ=UTC printf '%(%Y-%m-%dT%H:%M:%SZ)T' -1; }

# ---------------------------------------------------------------------------
# tmpfs layout
# ---------------------------------------------------------------------------

init_rundir() {
  [[ -d $RUNDIR && -w $RUNDIR ]] || die "$RUNDIR must be a writable tmpfs (the launcher mounts it)"
  mkdir -p "$HOME" "$GNUPGHOME" "$TMPDIR" "$RUNDIR/pass" "$RUNDIR/work"
  chmod 700 "$HOME" "$GNUPGHOME" "$TMPDIR" "$RUNDIR/pass" "$RUNDIR/work"
}

# Removes every passfile and stops gpg-agent (it may still hold key material).
# Runs from EXIT traps, so it must not fail.
scrub_secrets() {
  rm -f "$RUNDIR"/pass/* 2>/dev/null || true
  gpgconf --kill all >/dev/null 2>&1 || true
}

# ---------------------------------------------------------------------------
# Configuration: validation and the merged "plan"
# ---------------------------------------------------------------------------

NAME=""
CFG_FILE=""
PLAN=""          # merged config as JSON (no secrets in it)
MB_COUNT=0
VALIDATION_ERRORS=()

verr() { VALIDATION_ERRORS+=("$1"); }

# "mailboxes/2/options/exclude/0" -> "mailboxes[2].options.exclude[0]"
loc() {
  local p=$1 out="" seg
  local -a segs=()
  IFS=/ read -r -a segs <<<"$p"
  for seg in "${segs[@]}"; do
    if [[ $seg =~ ^[0-9]+$ ]]; then out+="[$seg]"; else out+="${out:+.}$seg"; fi
  done
  printf '%s' "${out:-<root>}"
}

re_host='^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$'
re_user='^[A-Za-z0-9][A-Za-z0-9._%+=@-]{0,253}$'
re_name='^[a-z0-9][a-z0-9-]{0,39}$'

# imapsync options the runner sets itself. Allowing them in extra_args would
# break the secrets handling (passwords on the command line), logging/state,
# or the meaning of a phase.
re_forbidden_arg='^--(no)?(password[12]?|passfile[12]?|showpasswords|host[12]|user[12]|port[12]|log|logfile|logdir|pidfile|pidfilelocking|tmpdir|justlogin|justfolders|justfoldersizes|dry|maxage|gmail[12]|office[12]|exchange[12]|oauthaccesstoken[12]|oauthdirect[12])(=.*)?$'

# Expected YAML tag for a path relative to a `defaults:` block (scope D) or a
# mailbox entry (scope M). Prints nothing for unknown paths.
schema_tag() {
  local scope=$1 rel=$2
  case "$scope:$rel" in
    [DM]:) echo '!!map' ;;
    [DM]:source | [DM]:destination | [DM]:options) echo '!!map' ;;
    [DM]:source/host | [DM]:source/security | [DM]:source/preset) echo '!!str' ;;
    [DM]:destination/host | [DM]:destination/security) echo '!!str' ;;
    [DM]:source/port | [DM]:destination/port) echo '!!int' ;;
    [DM]:source/tls_verify | [DM]:destination/tls_verify) echo '!!bool' ;;
    [DM]:options/exclude | [DM]:options/extra_args) echo '!!seq' ;;
    [DM]:options/exclude/* | [DM]:options/extra_args/*)
      [[ ${rel##*/} =~ ^[0-9]+$ ]] && echo '!!str' ;;
    [DM]:options/folder_map) echo '!!map' ;;
    [DM]:options/folder_map/*) echo '!!str' ;;   # keys are free-form folder names
    D:options/parallel) echo '!!int' ;;
    D:delta) echo '!!map' ;;
    D:delta/maxage_days) echo '!!int' ;;
    M:source_user | M:dest_user) echo '!!str' ;;
  esac
}

tag_desc() {
  case "$1" in
    '!!map') echo "a mapping" ;; '!!seq') echo "a list" ;; '!!str') echo "a string" ;;
    '!!int') echo "an integer" ;; '!!bool') echo "true or false" ;; *) echo "$1" ;;
  esac
}

# Value checks for scalars, keyed on the last path segment.
check_value() {
  local where=$1 key=$2 val=$3 rel=$4
  case "$key" in
    host) [[ $val =~ $re_host ]] || verr "$where: '$val' is not a valid hostname" ;;
    port) ((val >= 1 && val <= 65535)) || verr "$where: port must be 1-65535" ;;
    security) [[ $val =~ ^(ssl|starttls|none)$ ]] || verr "$where: must be ssl, starttls or none" ;;
    preset)
      [[ $val =~ ^(auto|gmail|generic)$ ]] || verr "$where: must be auto, gmail or generic"
      ;;
    parallel) ((val >= 1 && val <= 20)) || verr "$where: must be 1-20" ;;
    maxage_days) ((val >= 1 && val <= 36500)) || verr "$where: must be 1-36500" ;;
    source_user | dest_user) [[ $val =~ $re_user ]] || verr "$where: '$val' contains characters that are not allowed" ;;
  esac
  if [[ $rel == options/extra_args/* && $val =~ $re_forbidden_arg ]]; then
    verr "$where: '$val' is set by mailmigrate itself and cannot be passed via extra_args"
  fi
  if [[ $rel == options/folder_map/* && ${rel#options/folder_map/} == *=* ]]; then
    verr "$where: folder names in folder_map cannot contain '=' (imapsync --f1f2 syntax)"
  fi
}

# Validates one YAML document. kind=migration or kind=defaults (defaults.yaml).
validate_doc() {
  local file=$1 kind=$2 label
  label=$(basename "$file")

  local yq_err
  if ! yq_err=$(yq 'true' "$file" 2>&1 >/dev/null); then
    verr "$label: not valid YAML: $yq_err"
    return
  fi
  # Control characters (tabs, newlines, ...) in any key or string value are
  # rejected: nothing legitimate needs them and they would break parsing below.
  local bad
  bad=$(yq '[(.. | select(tag == "!!str") | select(test("[\x00-\x1f\x7f]"))),
             (.. | select(tag == "!!map") | keys | .[] | select(tag == "!!str") | select(test("[\x00-\x1f\x7f]")))] | length' "$file")
  if [[ $bad != 0 ]]; then
    verr "$label: contains tabs, newlines or other control characters in a key or value"
    return
  fi

  # Fields are separated by \x1f (unit separator): unlike tab it is not an IFS
  # whitespace character, so empty fields (the root path, empty values) survive.
  local p tag val
  while IFS=$US read -r p tag val; do
    local where seg=${p##*/}
    where="$label: $(loc "$p")"
    # A password-like key anywhere is an error, except folder names under folder_map.
    if [[ $p != */folder_map/* ]] && [[ ${seg,,} =~ ^(password[12]?|passwd|pass|passphrase|passfile[12]?|secrets?)$ ]]; then
      verr "$where: passwords do not belong in YAML; set them with: ./mailmigrate secrets <file>"
      continue
    fi

    local want="" scope="" rel=""
    if [[ $kind == defaults ]]; then
      case "$p" in
        "") want='!!map' ;;
        defaults) want='!!map' ;;
        defaults/*) scope=D rel=${p#defaults/} ;;
      esac
    else
      case "$p" in
        "") want='!!map' ;;
        version) want='!!int' ;;
        name | note) want='!!str' ;;
        defaults) want='!!map' ;;
        defaults/*) scope=D rel=${p#defaults/} ;;
        mailboxes) want='!!seq' ;;
        mailboxes/*)
          local rest=${p#mailboxes/}
          if [[ $rest =~ ^[0-9]+$ ]]; then
            want='!!map'
          else
            scope=M rel=${rest#*/}
          fi
          ;;
      esac
    fi
    [[ -n $scope ]] && want=$(schema_tag "$scope" "$rel")

    if [[ -z $want ]]; then
      # Report only the topmost unknown key, not everything below it.
      [[ -n ${UNKNOWN_PREFIX:-} && $p == "$UNKNOWN_PREFIX"/* ]] && continue
      UNKNOWN_PREFIX=$p
      verr "$where: unknown key '$seg'"
      continue
    fi
    if [[ $tag != "$want" ]]; then
      verr "$where: must be $(tag_desc "$want")"
      continue
    fi
    case "$tag" in
      '!!str' | '!!int') check_value "$where" "$seg" "$val" "$rel" ;;
    esac
  done < <(yq ".. | (path | join(\"/\")) + \"$US\" + tag + \"$US\" + (select(kind == \"scalar\") | to_string // \"\")" "$file")
  UNKNOWN_PREFIX=""
}

# Validates the migration file (and defaults.yaml) and builds PLAN.
load_config() {
  NAME=$1
  [[ $NAME =~ $re_name ]] || die "invalid migration name '$NAME' (allowed: [a-z0-9-])"
  CFG_FILE="$MIG/$NAME.yaml"
  [[ -r $CFG_FILE ]] || die "$CFG_FILE not found (the launcher mounts the migration directory)"

  VALIDATION_ERRORS=()
  validate_doc "$CFG_FILE" migration
  [[ -f $DEFAULTS_FILE ]] && validate_doc "$DEFAULTS_FILE" defaults

  if ((${#VALIDATION_ERRORS[@]} == 0)); then
    local version name nmb
    version=$(yq '.version // ""' "$CFG_FILE")
    name=$(yq '.name // ""' "$CFG_FILE")
    nmb=$(yq '.mailboxes | length' "$CFG_FILE")
    [[ $version == 1 ]] || verr "version: required, must be 1"
    [[ -n $name ]] || verr "name: required"
    [[ -z $name || $name == "$NAME" ]] || verr "name: '$name' must match the file name ($NAME.yaml)"
    [[ $nmb =~ ^[1-9] ]] || verr "mailboxes: at least one mailbox is required"
    local dup
    while IFS= read -r dup; do
      [[ -n $dup ]] && verr "mailboxes: source_user '$dup' appears more than once"
    done < <(yq '.mailboxes[].source_user | downcase' "$CFG_FILE" | sort | uniq -d)
    local missing
    while IFS= read -r missing; do
      [[ -n $missing ]] && verr "mailboxes[$missing]: source_user is required"
    done < <(yq '.mailboxes | to_entries | .[] | select(.value.source_user == null) | .key' "$CFG_FILE")
  fi

  if ((${#VALIDATION_ERRORS[@]} == 0)); then
    build_plan
    local i
    for ((i = 0; i < MB_COUNT; i++)); do
      local u sh dh
      { read -r u; read -r sh; read -r dh; } < <(plan ".mailboxes[$i] | [.source_user, (.source.host // \"\"), (.destination.host // \"\")] | .[]")
      [[ -n $sh ]] || verr "$u: source.host is not set (in the mailbox, defaults: or defaults.yaml)"
      [[ -n $dh ]] || verr "$u: destination.host is not set (in the mailbox, defaults: or defaults.yaml)"
    done
  fi

  if ((${#VALIDATION_ERRORS[@]} > 0)); then
    printf 'Validation failed (%d problem(s)):\n' "${#VALIDATION_ERRORS[@]}" >&2
    printf '  - %s\n' "${VALIDATION_ERRORS[@]}" >&2
    exit 1
  fi
}

# Merge order: defaults.yaml < file defaults: < mailbox. yq's `*` deep-merges
# maps and replaces lists, which is the agreed semantics.
build_plan() {
  local g='{}'
  [[ -f $DEFAULTS_FILE ]] && g=$(yq -o=json -I0 '.defaults // {}' "$DEFAULTS_FILE")
  # Scalars are read into variables before `del`, because yq's del modifies
  # the node a variable is bound to.
  # shellcheck disable=SC2016 # $g/$d/... are yq variables, not shell ones
  PLAN=$(G=$g yq -o=json -I0 '
    (strenv(G) | from_yaml) as $g |
    ($g * (.defaults // {})) as $d |
    ($d.options.parallel // 2) as $par |
    ($d.delta.maxage_days // 14) as $age |
    ($d | del(.delta) | del(.options.parallel)) as $base |
    {"parallel": $par, "maxage_days": $age, "mailboxes": (.mailboxes | map($base * .))}
    | with(.mailboxes[];
        .dest_user = (.dest_user // .source_user) |
        .source.security = (.source.security // "ssl") |
        .source.port = (.source.port // (if .source.security == "ssl" then 993 else 143 end)) |
        .source.tls_verify = (if .source.tls_verify == null then true else .source.tls_verify end) |
        .source.preset = (.source.preset // "auto") |
        .source.preset = (if .source.preset != "auto" then .source.preset
                          elif ((.source.host // "") | test("(?i)(^|\.)(gmail|googlemail)\.com$")) then "gmail"
                          else "generic" end) |
        .destination.security = (.destination.security // "ssl") |
        .destination.port = (.destination.port // (if .destination.security == "ssl" then 993 else 143 end)) |
        .destination.tls_verify = (if .destination.tls_verify == null then true else .destination.tls_verify end) |
        .options.exclude = (.options.exclude // []) |
        .options.folder_map = (.options.folder_map // {}) |
        .options.extra_args = (.options.extra_args // []))' "$CFG_FILE")
  MB_COUNT=$(plan '.mailboxes | length')
}

# Reads from the merged plan. To get several values, build an array and
# unpack it ([.a, .b.c] | .[]): yq v4 evaluates nested paths after a bare
# comma (.a, .b.c) against the wrong node and returns null.
plan() { printf '%s' "$PLAN" | yq -p=json -r "$1" -; }

mailbox_index() {
  local want=${1,,} i u
  for ((i = 0; i < MB_COUNT; i++)); do
    u=$(plan ".mailboxes[$i].source_user")
    [[ ${u,,} == "$want" ]] && { echo "$i"; return 0; }
  done
  return 1
}

# ---------------------------------------------------------------------------
# Passphrase and secrets file
# ---------------------------------------------------------------------------

PASSPHRASE=""
SECRETS_YAML=""             # decrypted secrets document, in memory only
declare -A SRC_PW=() DST_PW=()

secrets_file() { printf '%s/%s.secrets.gpg' "$MIG" "$NAME"; }

# Reads one secret line into the named variable: hidden input on a TTY, a
# plain line from stdin otherwise (automated tests only; never env or argv).
read_secret() {
  local __var=$1 prompt=$2 __val=""
  if [[ -t 0 ]]; then
    IFS= read -r -s -p "$prompt" __val || true
    printf '\n' >&2
  else
    printf '%s' "$prompt" >&2
    IFS= read -r __val || true
    printf '\n' >&2
  fi
  printf -v "$__var" '%s' "$__val"
}

# gpg reads the passphrase from fd 3, which is a pipe fed by printf (a builtin).
decrypt_secrets() {
  local file
  file=$(secrets_file)
  [[ -f $file ]] || die "no secrets file yet ($NAME.secrets.gpg); run: ./mailmigrate secrets <file>"
  local out rc=0
  out=$(LC_ALL=C "${GPG_BASE[@]}" --decrypt "$file" 3< <(printf '%s' "$PASSPHRASE") 2>/dev/null) || rc=$?
  gpgconf --kill all >/dev/null 2>&1 || true
  if ((rc != 0)); then
    return 1
  fi
  SECRETS_YAML=$out
  if [[ $(printf '%s' "$SECRETS_YAML" | yq '(.version == 1) and (.mailboxes | tag == "!!map")' - 2>/dev/null) != true ]]; then
    die "the secrets file decrypted, but its content is not a mailmigrate secrets document"
  fi
  load_secret_maps
}

# Fills SRC_PW/DST_PW from SECRETS_YAML. Keys are not secret; values travel
# through a pipe from yq into `read`.
load_secret_maps() {
  SRC_PW=() DST_PW=()
  local key val
  while IFS= read -r key; do
    [[ -n $key ]] || continue
    IFS= read -r -d '' val < <(printf '%s' "$SECRETS_YAML" | K=$key yq -r '.mailboxes[strenv(K)].source // ""' -) || true
    SRC_PW[$key]=${val%$'\n'}
    IFS= read -r -d '' val < <(printf '%s' "$SECRETS_YAML" | K=$key yq -r '.mailboxes[strenv(K)].dest // ""' -) || true
    DST_PW[$key]=${val%$'\n'}
  done < <(printf '%s' "$SECRETS_YAML" | yq -r '.mailboxes | keys | .[]' -)
}

# YAML double-quoted scalar, built with builtins only.
yaml_dq() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  printf '"%s"' "$s"
}

encrypt_secrets() {
  local doc="" key line file tmp
  printf -v doc 'version: 1\nmailboxes:\n'
  for key in "${!SRC_PW[@]}"; do
    printf -v line '  %s:\n    source: %s\n    dest: %s\n' "$(yaml_dq "$key")" "$(yaml_dq "${SRC_PW[$key]}")" "$(yaml_dq "${DST_PW[$key]}")"
    doc+=$line
  done
  file=$(secrets_file)
  tmp="$file.tmp"
  rm -f "$tmp"
  # Plaintext goes into gpg through a pipe; only ciphertext touches the disk.
  printf '%s' "$doc" | LC_ALL=C "${GPG_BASE[@]}" "${GPG_ENCRYPT[@]}" --output "$tmp" 3< <(printf '%s' "$PASSPHRASE") ||
    { rm -f "$tmp"; die "gpg failed to encrypt the secrets file"; }
  gpgconf --kill all >/dev/null 2>&1 || true
  chmod 600 "$tmp"
  mv -f "$tmp" "$file"
}

# Lists mailboxes with missing passwords and secrets for unknown mailboxes.
SECRETS_MISSING=() SECRETS_EXTRA=()
secrets_completeness() {
  SECRETS_MISSING=() SECRETS_EXTRA=()
  local i u key found
  declare -A in_yaml=()
  for ((i = 0; i < MB_COUNT; i++)); do
    u=$(plan ".mailboxes[$i].source_user")
    in_yaml[$u]=1
    if [[ -z ${SRC_PW[$u]:-} || -z ${DST_PW[$u]:-} ]]; then
      SECRETS_MISSING+=("$u")
    fi
  done
  for key in "${!SRC_PW[@]}"; do
    found=${in_yaml[$key]:-}
    [[ -n $found ]] || SECRETS_EXTRA+=("$key")
  done
}

# For check/run: decrypt and require an exact match between YAML and secrets.
# Prints a reason and returns non-zero on failure (callers decide how to report).
unlock_and_verify() {
  if ! decrypt_secrets; then
    PASSPHRASE=""
    UNLOCK_ERROR="wrong passphrase (or the secrets file was modified); nothing was contacted"
    return 1
  fi
  PASSPHRASE=""
  secrets_completeness
  if ((${#SECRETS_MISSING[@]} > 0)); then
    UNLOCK_ERROR="no (complete) passwords for: ${SECRETS_MISSING[*]}; run: ./mailmigrate secrets <file>"
    return 1
  fi
  if ((${#SECRETS_EXTRA[@]} > 0)); then
    UNLOCK_ERROR="the secrets file has entries for mailboxes not in the YAML: ${SECRETS_EXTRA[*]}; run: ./mailmigrate secrets <file> to remove them"
    return 1
  fi
}

# ---------------------------------------------------------------------------
# imapsync argument building
# ---------------------------------------------------------------------------

# Reads a preset file: one option per line, first space separates the value.
read_preset() {
  local file="$PRESETS/$1.args" line opt
  [[ -r $file ]] || die "preset file $file missing from the image"
  PRESET_ARGS=()
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%"${line##*[![:space:]]}"}   # strip trailing whitespace
    [[ -z $line || $line == \#* ]] && continue
    opt=${line%% *}
    if [[ $line == *" "* ]]; then
      PRESET_ARGS+=("$opt" "${line#* }")
    else
      PRESET_ARGS+=("$opt")
    fi
  done <"$file"
}

# Connection arguments for one side. $1=1|2 (imapsync side), $2=source|destination, $3=mailbox index.
conn_args() {
  local n=$1 side=$2 i=$3 host port sec verify user
  { read -r host; read -r port; read -r sec; read -r verify; } < <(plan ".mailboxes[$i].$side | [.host, .port, .security, .tls_verify] | .[]")
  if [[ $side == source ]]; then user=$(plan ".mailboxes[$i].source_user"); else user=$(plan ".mailboxes[$i].dest_user"); fi
  CONN_ARGS+=("--host$n" "$host" "--port$n" "$port" "--user$n" "$user")
  case "$sec" in
    ssl) CONN_ARGS+=("--ssl$n") ;;
    starttls) CONN_ARGS+=("--tls$n" "--nossl$n") ;;
    # Explicitly plain: otherwise imapsync upgrades with STARTTLS when offered.
    none) CONN_ARGS+=("--nossl$n" "--notls$n") ;;
  esac
  if [[ $sec != none && $verify == true ]]; then
    # imapsync defaults to SSL_VERIFY_NONE (FAQ.Security). Verify the chain
    # and, explicitly (also for STARTTLS), the hostname.
    CONN_ARGS+=("--sslargs$n" "SSL_verify_mode=1"
      "--sslargs$n" "SSL_verifycn_scheme=imap"
      "--sslargs$n" "SSL_verifycn_name=$host")
  fi
}

# Writes the two passfiles for mailbox $1 (files named by index, not user).
write_passfiles() {
  local i=$1 u
  u=$(plan ".mailboxes[$i].source_user")
  PASSFILE1="$RUNDIR/pass/$i.src"
  PASSFILE2="$RUNDIR/pass/$i.dst"
  printf '%s\n' "${SRC_PW[$u]}" >"$PASSFILE1"
  printf '%s\n' "${DST_PW[$u]}" >"$PASSFILE2"
}

remove_passfiles() {
  rm -f "${PASSFILE1:-/nonexistent}" "${PASSFILE2:-/nonexistent}" 2>/dev/null || true
}

# Escapes regex metacharacters; the result is valid both as a Perl regex
# (imapsync --exclude) and as a POSIX ERE (grep -E).
regex_escape() { printf '%s' "$1" | sed 's/[][\\.^$*+?(){}|]/\\&/g'; }

# Gmail folder ordering from special-use flags (see presets/gmail.args).
# Reads the raw "* LIST (...)" lines of host1 from a --justfolders log.
GMAIL_ARGS=() GMAIL_ALL_FOLDER=""
gmail_folder_args() {
  local log=$1 line attrs name in_host1=0
  local sent="" all=""
  local -a excl=()
  GMAIL_ARGS=() GMAIL_ALL_FOLDER=""
  while IFS= read -r line; do
    # imapsync logs the server's raw LIST responses, CRLF included; a kept
    # "\r" would end up in every folder name and silently match nothing.
    line=${line%$'\r'}
    case "$line" in
      "Host1: folders list"*) in_host1=1; continue ;;
      "Host2: folders list"*) break ;;
    esac
    ((in_host1)) || continue
    [[ $line =~ ^\*\ LIST\ \(([^\)]*)\)\ (\"[^\"]*\"|NIL)\ (.*)$ ]] || continue
    attrs=${BASH_REMATCH[1]}
    name=${BASH_REMATCH[3]}
    if [[ $name == \"*\" ]]; then
      name=${name:1:${#name}-2}
      name=${name//\\\"/\"}
      name=${name//\\\\/\\}
    fi
    case " $attrs " in
      *' \All '*) all=$name ;;
      *' \Sent '*) sent=$name ;;
      *' \Junk '* | *' \Flagged '* | *' \Important '*) excl+=("$name") ;;
      *' \Drafts '* | *' \Trash '* | *' \Archive '*) ;;
      *)
        # Any other child of the [Gmail] system parent (e.g. Chats) has no
        # destination equivalent; the FAQ says chats do not transfer well.
        [[ $name =~ ^\[(Gmail|Google\ Mail)\]/ ]] && excl+=("$name")
        ;;
    esac
  done <"$log"
  GMAIL_ARGS+=(--folderfirst INBOX)
  [[ -n $sent ]] && GMAIL_ARGS+=(--folderfirst "$sent")
  if [[ -n $all ]]; then
    GMAIL_ARGS+=(--folderlast "$all")
    GMAIL_ALL_FOLDER=$all
  fi
  local e
  for e in "${excl[@]}"; do
    GMAIL_ARGS+=(--exclude "^$(regex_escape "$e")\$")
  done
}

# ---------------------------------------------------------------------------
# Log parsing (best-effort; the log is the source of truth)
# ---------------------------------------------------------------------------

# Prints the number from the LAST line matching an ERE with one capture group.
last_num() {
  local re=$1 file=$2 line v=""
  while IFS= read -r line; do
    [[ $line =~ $re ]] && v=${BASH_REMATCH[1]}
  done < <(grep -E "$re" "$file" 2>/dev/null || true)
  printf '%s' "$v"
}

# Sets ST_* from the final statistics block of an imapsync log. Wording
# copied from imapsync 2.314 (sub stats and sub foldersizes).
parse_stats() {
  local f=$1
  ST_TRANSFERRED=$(last_num '^Messages transferred +: ([0-9]+)' "$f")
  ST_SKIPPED=$(last_num '^Messages skipped +: ([0-9]+)' "$f")
  ST_ERRORS=$(last_num '^Detected ([0-9]+) errors' "$f")
  ST_SRC_MSGS=$(last_num '^Host1 Nb messages: +([0-9]+) messages' "$f")
  ST_DST_MSGS=$(last_num '^Host2 Nb messages: +([0-9]+) messages' "$f")
  ST_MISSING=$(last_num '^Messages found in host1 not in host2 +: ([0-9]+) messages' "$f")
  ST_CROSSDUP=$(last_num '^Messages found crossduplicate on host2 +: ([0-9]+)' "$f")
  ST_VERDICT=""
  if grep -q '^The sync looks good' "$f" 2>/dev/null; then
    ST_VERDICT=good
  elif grep -q '^The sync is not finished' "$f" 2>/dev/null; then
    ST_VERDICT=unfinished
  fi
}

# ---------------------------------------------------------------------------
# State files
# ---------------------------------------------------------------------------

IMAPSYNC_VERSION=""
imapsync_version() {
  [[ -n $IMAPSYNC_VERSION ]] || IMAPSYNC_VERSION=$(imapsync --version 2>/dev/null | tail -n 1 | tr -d '[:space:]')
  printf '%s' "$IMAPSYNC_VERSION"
}

# Writes state JSON atomically. All values come from S_* variables; numbers
# that are empty become null.
write_state() {
  local file=$1 tmp="$1.tmp.$BASHPID"
  S_IMAPSYNC=$(imapsync_version) \
    S_IMAGE=${MAILMIGRATE_IMAGE:-unknown} S_IMAGE_ID=${MAILMIGRATE_IMAGE_ID:-unknown} \
    yq -n -o=json '
      .mailbox = strenv(S_MAILBOX) |
      .dest_user = strenv(S_DEST) |
      .phase = strenv(S_PHASE) |
      .dry = (strenv(S_DRY) == "true") |
      .status = strenv(S_STATUS) |
      .exit_code = ((strenv(S_RC) | select(. != "") | to_number) // null) |
      .exit_name = ((strenv(S_RC_NAME) | select(. != "")) // null) |
      .started = strenv(S_STARTED) |
      .started_epoch = (strenv(S_STARTED_EPOCH) | to_number) |
      .ended = ((strenv(S_ENDED) | select(. != "")) // null) |
      .ended_epoch = ((strenv(S_ENDED_EPOCH) | select(. != "") | to_number) // null) |
      .imapsync_version = strenv(S_IMAPSYNC) |
      .image = strenv(S_IMAGE) |
      .image_id = strenv(S_IMAGE_ID) |
      .log = strenv(S_LOG) |
      .note = ((strenv(S_NOTE) | select(. != "")) // null) |
      .stats_best_effort = {
        "transferred": ((strenv(ST_TRANSFERRED) | select(. != "") | to_number) // null),
        "skipped": ((strenv(ST_SKIPPED) | select(. != "") | to_number) // null),
        "errors": ((strenv(ST_ERRORS) | select(. != "") | to_number) // null),
        "src_msgs": ((strenv(ST_SRC_MSGS) | select(. != "") | to_number) // null),
        "dst_msgs": ((strenv(ST_DST_MSGS) | select(. != "") | to_number) // null),
        "in_src_not_in_dst": ((strenv(ST_MISSING) | select(. != "") | to_number) // null),
        "crossduplicates_skipped": ((strenv(ST_CROSSDUP) | select(. != "") | to_number) // null),
        "verdict": ((strenv(ST_VERDICT) | select(. != "")) // null)
      }' >"$tmp"
  mv -f "$tmp" "$file"
}

reset_stats() {
  ST_TRANSFERRED="" ST_SKIPPED="" ST_ERRORS="" ST_SRC_MSGS="" ST_DST_MSGS=""
  ST_MISSING="" ST_CROSSDUP="" ST_VERDICT=""
}

status_for_rc() {
  case "$1" in
    0) echo ok ;;
    6 | 143) echo stopped ;; # EX_BY_SIGNAL, or SIGTERM before imapsync's handler ran
    111) echo errors ;;
    *) echo failed ;;
  esac
}

# Exported for yq's strenv() only; none of these are secret.
export S_MAILBOX S_DEST S_PHASE S_DRY S_STATUS S_RC S_RC_NAME S_STARTED S_STARTED_EPOCH \
  S_ENDED S_ENDED_EPOCH S_LOG S_NOTE ST_TRANSFERRED ST_SKIPPED ST_ERRORS ST_SRC_MSGS \
  ST_DST_MSGS ST_MISSING ST_CROSSDUP ST_VERDICT

# ---------------------------------------------------------------------------
# Parallel workers
# ---------------------------------------------------------------------------

STOPPING=0
WORKER_PIDS=()

on_stop_signal() {
  STOPPING=1
  printf '%s stop requested; stopping running mailboxes\n' "$(now_iso)"
  local p
  for p in "${WORKER_PIDS[@]}"; do kill -TERM "$p" 2>/dev/null || true; done
}

# Runs "$fn <index>" for every index in SELECTED, at most $max at a time.
run_parallel() {
  local max=$1 fn=$2 idx
  WORKER_PIDS=()
  for idx in "${SELECTED[@]}"; do
    ((STOPPING)) && break
    while (($(jobs -rp | wc -l) >= max)); do wait -n 2>/dev/null || true; done
    ((STOPPING)) && break
    "$fn" "$idx" &
    WORKER_PIDS+=($!)
  done
  # `wait` returns early when a trap fires, so loop until all workers are gone.
  while (($(jobs -rp | wc -l) > 0)); do wait -n 2>/dev/null || true; done
}

# Runs imapsync in the background and waits, so a TERM trap can forward the
# signal (bash defers traps until a foreground child exits).
IMAPSYNC_PID=""
run_imapsync() {
  local errfile=$1
  shift
  imapsync "$@" >/dev/null 2>>"$errfile" &
  IMAPSYNC_PID=$!
  local rc=0
  while :; do
    rc=0
    wait "$IMAPSYNC_PID" || rc=$?
    kill -0 "$IMAPSYNC_PID" 2>/dev/null || break
  done
  IMAPSYNC_PID=""
  [[ -s $errfile ]] || rm -f "$errfile"
  return "$rc"
}

worker_on_term() {
  [[ -n $IMAPSYNC_PID ]] && kill -TERM "$IMAPSYNC_PID" 2>/dev/null
  WORKER_STOPPED=1
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

# Parses run options (shared by `validate --phase` and `run`) into PHASE,
# PHASE_DIR, DRY, RUN_ONLY, RUN_ONLY_FAILED.
RUN_ONLY=() RUN_ONLY_FAILED=0
parse_run_options() {
  PHASE=${1:-}
  shift || true
  [[ $PHASE =~ ^(initial|delta)$ ]] || die "phase must be initial or delta"
  RUN_ONLY=() RUN_ONLY_FAILED=0 DRY=0
  while (($#)); do
    case "$1" in
      --mailbox) RUN_ONLY+=("${2:?--mailbox needs a user}"); shift 2 ;;
      --only-failed) RUN_ONLY_FAILED=1; shift ;;
      --dry) DRY=1; shift ;;
      *) die "unknown option $1" ;;
    esac
  done
  PHASE_DIR=$PHASE
  ((DRY)) && PHASE_DIR="$PHASE-dry"
  return 0
}

# Fills SELECTED with mailbox indexes. --only-failed means: every mailbox
# whose last run of this phase did not end "ok" (including never run).
select_mailboxes() {
  SELECTED=()
  local i u r st
  for r in "${RUN_ONLY[@]}"; do
    mailbox_index "$r" >/dev/null || { SELECT_ERROR="--mailbox: '$r' is not a source_user in the YAML"; return 1; }
  done
  for ((i = 0; i < MB_COUNT; i++)); do
    u=$(plan ".mailboxes[$i].source_user")
    if ((${#RUN_ONLY[@]})); then
      local hit=0
      for r in "${RUN_ONLY[@]}"; do [[ ${r,,} == "${u,,}" ]] && hit=1; done
      ((hit)) || continue
    fi
    if ((RUN_ONLY_FAILED)); then
      st=$(yq -r '.status // ""' "$MIG/state/$PHASE_DIR/$u.json" 2>/dev/null || true)
      [[ $st == ok ]] && continue
    fi
    SELECTED+=("$i")
  done
  if ((${#SELECTED[@]} == 0)); then
    SELECT_ERROR="nothing to do: no mailbox matches the selection"
    return 1
  fi
}

cmd_validate() {
  if [[ ${1:-} == --phase ]]; then
    shift
    parse_run_options "$@"
    select_mailboxes || die "$SELECT_ERROR"
    printf 'OK: %s is valid; %s%s will sync %d of %d mailbox(es)\n' "$(basename "$CFG_FILE")" "$PHASE" \
      "$( ((DRY)) && echo ' (dry run)')" "${#SELECTED[@]}" "$MB_COUNT"
    warn_image_mismatch
  else
    (($# == 0)) || die "validate: unknown option $1"
    printf 'OK: %s is valid (%d mailbox(es))\n' "$(basename "$CFG_FILE")" "$MB_COUNT"
  fi
}

# Initial and delta of one migration should use the same image. Compares this
# run's image id with the ids recorded in earlier (non-dry) state files.
warn_image_mismatch() {
  local mine=${MAILMIGRATE_IMAGE_ID:-} f id
  [[ -n $mine && $mine != unknown ]] || return 0
  declare -A seen=()
  for f in "$MIG"/state/initial/*.json "$MIG"/state/delta/*.json; do
    id=$(yq -r '.image_id // ""' "$f" 2>/dev/null) || continue
    [[ -n $id && $id != unknown && $id != "$mine" ]] && seen[$id]=1
  done
  if ((${#seen[@]} > 0)); then
    warn "earlier runs of this migration used a different image (${!seen[*]}); this run uses $mine. Initial and delta should use the same image; see README 'Updating'."
  fi
}

cmd_secrets() {
  local -a reset=()
  while (($#)); do
    case "$1" in
      --reset) reset+=("${2:?--reset needs a user}"); shift 2 ;;
      *) die "secrets: unknown option $1" ;;
    esac
  done
  local r idx
  for r in "${reset[@]}"; do
    idx=$(mailbox_index "$r") || die "--reset: '$r' is not a source_user in the YAML"
  done
  init_rundir
  trap scrub_secrets EXIT

  local file
  file=$(secrets_file)
  if [[ -f $file ]]; then
    read_secret PASSPHRASE "Passphrase for $NAME: "
    decrypt_secrets || die "wrong passphrase (or the secrets file was modified)"
  else
    local again=""
    printf 'No secrets file yet; choose a passphrase (at least %d characters). It is never stored: keep it in your password manager.\n' "$MIN_PASSPHRASE_LEN" >&2
    read_secret PASSPHRASE "New passphrase for $NAME: "
    ((${#PASSPHRASE} >= MIN_PASSPHRASE_LEN)) || die "passphrase too short (minimum $MIN_PASSPHRASE_LEN characters)"
    read_secret again "Repeat passphrase: "
    [[ $again == "$PASSPHRASE" ]] || die "passphrases do not match"
    again=""
  fi

  # Entries for mailboxes that are no longer in the YAML: removing them is the
  # only way to satisfy the "no extra secrets" rule.
  secrets_completeness
  if ((${#SECRETS_EXTRA[@]} > 0)); then
    printf 'The secrets file has passwords for mailboxes that are not in the YAML:\n' >&2
    printf '  %s\n' "${SECRETS_EXTRA[@]}" >&2
    local answer=""
    read -r -p "Remove them? [y/N] " answer || true
    [[ $answer =~ ^[yY] ]] || die "aborted; nothing was changed"
    local k
    for k in "${SECRETS_EXTRA[@]}"; do unset "SRC_PW[$k]" "DST_PW[$k]"; done
  fi

  local i u preset changed=0 pw
  for ((i = 0; i < MB_COUNT; i++)); do
    u=$(plan ".mailboxes[$i].source_user")
    preset=$(plan ".mailboxes[$i].source.preset")
    local force=0
    for r in "${reset[@]}"; do [[ ${r,,} == "${u,,}" ]] && force=1; done
    if ((!force)) && [[ -n ${SRC_PW[$u]:-} && -n ${DST_PW[$u]:-} ]]; then
      printf '%s: both passwords already set (use --reset %s to replace)\n' "$u" "$u" >&2
      continue
    fi
    printf '%s -> %s\n' "$u" "$(plan ".mailboxes[$i].dest_user")" >&2
    while :; do
      read_secret pw "  source password: "
      if [[ $preset == gmail && $pw == *" "* ]]; then
        # Google shows app passwords in groups of four for readability; the
        # spaces are not part of the password (imapsync Gmail FAQ).
        pw=${pw// /}
        printf '  (removed the spaces from the Gmail app password)\n' >&2
      fi
      [[ -n $pw && $pw != *[[:cntrl:]]* ]] && break
      [[ -t 0 ]] || die "empty or invalid source password for $u"
      printf '  empty or contains control characters, try again\n' >&2
    done
    SRC_PW[$u]=$pw
    while :; do
      read_secret pw "  destination password: "
      [[ -n $pw && $pw != *[[:cntrl:]]* ]] && break
      [[ -t 0 ]] || die "empty or invalid destination password for $u"
      printf '  empty or contains control characters, try again\n' >&2
    done
    DST_PW[$u]=$pw
    pw=""
    changed=1
  done

  if ((changed == 0 && ${#SECRETS_EXTRA[@]} == 0)) && [[ -f $file ]]; then
    printf 'Nothing to change.\n' >&2
    return 0
  fi
  encrypt_secrets
  printf 'Saved %s (%d mailbox(es)).\n' "$(basename "$file")" "${#SRC_PW[@]}" >&2
}

# Per-mailbox check: login on both sides plus folder sizes, in one imapsync run.
check_worker() {
  local i=$1 u log out
  trap 'worker_on_term' TERM
  trap 'remove_passfiles' EXIT
  u=$(plan ".mailboxes[$i].source_user")
  log="$MIG/logs/check/$u.log"
  out="$RUNDIR/work/check.$i"
  rm -f "$log"
  write_passfiles "$i"
  CONN_ARGS=()
  conn_args 1 source "$i"
  conn_args 2 destination "$i"
  local rc=0
  run_imapsync "$MIG/logs/check/$u.stderr" "${CONN_ARGS[@]}" \
    --passfile1 "$PASSFILE1" --passfile2 "$PASSFILE2" \
    --automap --justfoldersizes \
    --log --logdir "$MIG/logs/check" --logfile "$u.log" \
    --tmpdir "$RUNDIR/work/tmp.$i" --pidfile "$RUNDIR/work/tmp.$i/imapsync.pid" || rc=$?
  remove_passfiles

  local src=ok dst=ok
  if grep -q '^Host1 failure: Error login' "$log" 2>/dev/null; then src=AUTH-FAIL
  elif grep -q '^Host1 failure' "$log" 2>/dev/null; then src=CONN-FAIL; fi
  if grep -q '^Host2 failure: Error login' "$log" 2>/dev/null; then dst=AUTH-FAIL
  elif grep -q '^Host2 failure' "$log" 2>/dev/null; then dst=CONN-FAIL; fi
  if ((rc != 0)) && [[ $src == ok && $dst == ok ]]; then src="?" dst="?"; fi

  local msgs size dmsgs note=""
  msgs=$(last_num '^Host1 Nb messages: +([0-9]+) messages' "$log")
  size=$(grep -E '^Host1 Total size:' "$log" 2>/dev/null | tail -n 1 | sed -E 's/.*\(([^)]*)\).*/\1/' || true)
  dmsgs=$(last_num '^Host2 Nb messages: +([0-9]+) messages' "$log")
  if [[ $(plan ".mailboxes[$i].source.preset") == gmail ]]; then
    local all allc
    all=$(grep -E '^Host1: special .* = \\All' "$log" 2>/dev/null | sed -E 's/^Host1: special (.*[^ ]) +=.*/\1/' | head -n 1 || true)
    if [[ -n $all ]]; then
      # Size line format: "Host1 folder    3/10 [<name>]   Size: 38456 Messages: 140 Biggest: 277"
      allc=$(last_num "^Host1 folder +[0-9]+/[0-9]+ \\[$(regex_escape "$all")\\] +Size: +[0-9]+ +Messages: +([0-9]+)" "$log")
      note="gmail: '$all' = ${allc:-?} unique msgs (MSGS counts label copies)"
    elif ((rc == 0)); then
      note="gmail: NO \\All folder found (All Mail hidden from IMAP in Gmail settings?)"
    fi
  fi
  ((rc != 0)) && note="exit $rc $(exit_name "$rc")${note:+; $note}"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$u" "$src" "$dst" "${msgs:--}" "${size:--}" "${dmsgs:--}" "$note" >"$out"
  return "$rc"
}

# Prints TSV rows from stdin as an aligned table (first row is the header).
print_table() {
  local -a rows=() widths=()
  local line i
  local -a cols
  while IFS= read -r line; do
    rows+=("$line")
    IFS=$'\t' read -r -a cols <<<"$line"
    for i in "${!cols[@]}"; do
      ((${#cols[i]} > ${widths[i]:-0})) && widths[i]=${#cols[i]}
    done
  done
  for line in "${rows[@]}"; do
    IFS=$'\t' read -r -a cols <<<"$line"
    local out=""
    for i in "${!cols[@]}"; do
      if ((i == ${#cols[@]} - 1)); then out+=${cols[$i]}; else printf -v out '%s%-*s  ' "$out" "${widths[$i]}" "${cols[$i]}"; fi
    done
    printf '%s\n' "${out%"${out##*[! ]}"}"
  done
}

cmd_check() {
  init_rundir
  trap scrub_secrets EXIT
  read_secret PASSPHRASE "Passphrase for $NAME: "
  unlock_and_verify || die "$UNLOCK_ERROR"
  mkdir -p "$MIG/logs/check"
  printf 'Checking %d mailbox(es): login on both sides + source folder sizes...\n' "$MB_COUNT" >&2
  SELECTED=()
  local i
  for ((i = 0; i < MB_COUNT; i++)); do SELECTED+=("$i"); done
  trap on_stop_signal TERM INT
  run_parallel "$(plan '.parallel')" check_worker
  {
    printf 'MAILBOX\tLOGIN SRC\tLOGIN DST\tSRC MSGS\tSRC SIZE\tDST MSGS\tNOTE\n'
    for ((i = 0; i < MB_COUNT; i++)); do
      if [[ -f $RUNDIR/work/check.$i ]]; then cat "$RUNDIR/work/check.$i"; else printf '%s\t-\t-\t-\t-\t-\tnot checked\n' "$(plan ".mailboxes[$i].source_user")"; fi
    done
  } | print_table
  printf '\nLogs: logs/check/<mailbox>.log (folder lists, special-folder mapping, sizes).\n'
  if [[ $(plan '[.mailboxes[] | select(.source.preset == "gmail")] | length') != 0 ]]; then
    cat <<'EOF'

Gmail: large mailboxes take long. The first 3 GB copy at full speed, then
imapsync slows down to 300 kB/s, and Google allows about 2.5 GB/day of IMAP
downloads per account. Plan on (size in GB / 2.5) days for the initial run of
a big mailbox and start it well before the cutover. If Gmail disconnects
("BYE"), resume with: ./mailmigrate initial <file> --only-failed
EOF
  fi
  local bad
  bad=$(cat "$RUNDIR"/work/check.* 2>/dev/null | awk -F'\t' '$2 != "ok" || $3 != "ok"' | wc -l)
  ((bad == 0)) || { printf '%d mailbox(es) need attention.\n' "$bad"; return 1; }
}

# --- detached runs: passphrase hand-off --------------------------------------
#
# The launcher starts the container with -d, then pipes the passphrase into
# `docker exec -i <container> runner.sh receive-passphrase`. That process
# writes it into a FIFO on the tmpfs, which the runner reads. A FIFO is a
# kernel pipe: the passphrase is never stored in a file, not even on tmpfs.
# A second FIFO carries the result ("OK ..." / "ERR ...") back, so the
# operator's SSH session shows immediately whether the run really started.

PASS_FIFO="$RUNDIR/passphrase.fifo"
ACK_FIFO="$RUNDIR/ack.fifo"

await_passphrase() {
  rm -f "$PASS_FIFO" "$ACK_FIFO"
  mkfifo -m 600 "$PASS_FIFO" "$ACK_FIFO"
  # Opening read-write never blocks, which lets `read -t` enforce the timeout.
  exec 3<>"$PASS_FIFO" 4<>"$ACK_FIFO"
  printf '%s waiting up to %ss for the passphrase\n' "$(now_iso)" "$PASSPHRASE_TIMEOUT"
  if ! IFS= read -r -t "$PASSPHRASE_TIMEOUT" PASSPHRASE <&3; then
    exec 3>&-
    rm -f "$PASS_FIFO"
    die "no passphrase received within ${PASSPHRASE_TIMEOUT}s"
  fi
  exec 3>&-
  rm -f "$PASS_FIFO"
}

ack() {
  { printf '%s\n' "$1" >&4; } 2>/dev/null || true
  { exec 4>&-; } 2>/dev/null || true
  rm -f "$ACK_FIFO"
}

cmd_receive_passphrase() {
  local i pp="" reply=""
  for ((i = 0; i < 100; i++)); do
    [[ -p $PASS_FIFO && -p $ACK_FIFO ]] && break
    sleep 0.1
  done
  [[ -p $PASS_FIFO ]] || die "the run is not waiting for a passphrase (did it exit? see: ./mailmigrate logs <file>)"
  IFS= read -r pp || true
  # Read-only open of the ack FIFO: if the runner exits without answering,
  # the read sees EOF instead of hanging.
  exec 5<"$ACK_FIFO"
  printf '%s\n' "$pp" >"$PASS_FIFO"
  pp=""
  IFS= read -r -t 120 reply <&5 || true
  exec 5<&-
  case "$reply" in
    OK\ *) printf '%s\n' "${reply#OK }"; return 0 ;;
    ERR\ *) printf 'error: %s\n' "${reply#ERR }" >&2; return 1 ;;
    *) printf 'error: the run stopped without answering; see: ./mailmigrate logs <file>\n' >&2; return 1 ;;
  esac
}

# --- initial / delta ----------------------------------------------------------

PHASE="" PHASE_DIR="" DRY=0

sync_worker() {
  local i=$1 u dest preset logdir statefile log
  WORKER_STOPPED=0
  trap 'worker_on_term' TERM
  trap 'remove_passfiles' EXIT
  { read -r u; read -r dest; read -r preset; } < <(plan ".mailboxes[$i] | [.source_user, .dest_user, .source.preset] | .[]")
  logdir="$MIG/logs/$PHASE_DIR"
  statefile="$MIG/state/$PHASE_DIR/$u.json"
  log="$logdir/$u.log"

  # imapsync truncates its logfile; keep the previous run's log for history.
  if [[ -f $log ]]; then
    local stamp
    stamp=$(date -u -r "$log" +%Y%m%dT%H%M%SZ)
    mv -f "$log" "$logdir/$u.$stamp.log"
  fi

  S_MAILBOX=$u S_DEST=$dest S_PHASE=$PHASE S_DRY=$([[ $DRY == 1 ]] && echo true || echo false)
  S_STARTED=$(now_iso) S_STARTED_EPOCH=$(now_epoch) S_ENDED="" S_ENDED_EPOCH=""
  S_LOG="logs/$PHASE_DIR/$u.log" S_RC="" S_RC_NAME="" S_STATUS=running S_NOTE=""
  reset_stats
  write_state "$statefile"
  printf '%s %s: started\n' "$(now_iso)" "$u"

  write_passfiles "$i"
  CONN_ARGS=()
  conn_args 1 source "$i"
  conn_args 2 destination "$i"
  local -a common=("${CONN_ARGS[@]}" --passfile1 "$PASSFILE1" --passfile2 "$PASSFILE2"
    --tmpdir "$RUNDIR/work/tmp.$i" --pidfile "$RUNDIR/work/tmp.$i/imapsync.pid")

  local rc=0
  local -a extra=()
  if [[ $preset == gmail ]]; then
    # Preflight: list the folders once to learn the (localized) special-use
    # names; see presets/gmail.args for why.
    run_imapsync "$logdir/$u.stderr" "${common[@]}" --justfolders --dry --nofoldersizes --automap \
      --log --logdir "$logdir" --logfile "$u.folders.log" || rc=$?
    if ((rc == 0)); then
      gmail_folder_args "$logdir/$u.folders.log"
      extra+=("${GMAIL_ARGS[@]}")
      if [[ -z $GMAIL_ALL_FOLDER ]]; then
        S_NOTE="no \\All (All Mail) folder visible over IMAP: archived mail without labels is not migrated"
        printf '%s %s: warning: %s\n' "$(now_iso)" "$u" "$S_NOTE"
      fi
    fi
  fi

  if ((rc == 0 && !WORKER_STOPPED)); then
    read_preset "$preset"
    local e k v
    local -a opts=()
    while IFS= read -r e; do [[ -n $e ]] && opts+=(--exclude "$e"); done < <(plan ".mailboxes[$i].options.exclude[]")
    while IFS=$US read -r k v; do [[ -n $k ]] && opts+=(--f1f2 "$k=$v"); done < <(plan ".mailboxes[$i].options.folder_map | to_entries | .[] | .key + \"$US\" + .value")
    [[ $PHASE == delta ]] && opts+=(--maxage "$(plan '.maxage_days')")
    ((DRY)) && opts+=(--dry)
    # extra_args go last so they can override preset values.
    while IFS= read -r e; do opts+=("$e"); done < <(plan ".mailboxes[$i].options.extra_args[]")
    rc=0
    run_imapsync "$logdir/$u.stderr" "${common[@]}" \
      --log --logdir "$logdir" --logfile "$u.log" \
      "${PRESET_ARGS[@]}" "${extra[@]}" "${opts[@]}" || rc=$?
  elif ((WORKER_STOPPED && rc == 0)); then
    rc=6
  fi
  remove_passfiles

  [[ -f $log ]] && parse_stats "$log"
  S_RC=$rc S_RC_NAME=$(exit_name "$rc") S_STATUS=$(status_for_rc "$rc")
  ((WORKER_STOPPED)) && S_STATUS=stopped
  S_ENDED=$(now_iso) S_ENDED_EPOCH=$(now_epoch)
  write_state "$statefile"
  printf '%s %s: %s (exit %s %s; transferred %s, errors %s)\n' "$(now_iso)" "$u" "$S_STATUS" "$rc" "$S_RC_NAME" \
    "${ST_TRANSFERRED:-?}" "${ST_ERRORS:-?}"
  return 0
}

cmd_run() {
  parse_run_options "$@"

  init_rundir
  mkdir -p "$MIG/logs/$PHASE_DIR" "$MIG/state/$PHASE_DIR"
  # Everything the runner prints also goes to runner.log, which outlives the
  # (--rm) container. Nothing secret is ever printed.
  exec > >(tee -a "$MIG/logs/$PHASE_DIR/runner.log") 2>&1
  trap 'scrub_secrets; ack "ERR ${DIE_MSG:-the run exited early; see: ./mailmigrate logs <file>}"' EXIT

  printf '%s %s %s%s: image %s (%s), imapsync %s\n' "$(now_iso)" "$NAME" "$PHASE" "$( ((DRY)) && echo ' (dry run)')" \
    "${MAILMIGRATE_IMAGE:-unknown}" "${MAILMIGRATE_IMAGE_ID:-unknown}" "$(imapsync_version)"

  # The launcher already ran `validate --phase` with the same options; this
  # repeats the selection against the state files as they are now.
  local i u st
  select_mailboxes || die "$SELECT_ERROR"

  await_passphrase
  if ! unlock_and_verify; then
    ack "ERR $UNLOCK_ERROR"
    die "$UNLOCK_ERROR"
  fi
  ack "OK unlocked; syncing ${#SELECTED[@]} mailbox(es), up to $(plan '.parallel') at a time"
  trap 'scrub_secrets' EXIT
  trap on_stop_signal TERM INT

  run_parallel "$(plan '.parallel')" sync_worker
  scrub_secrets
  SRC_PW=() DST_PW=() SECRETS_YAML=""

  # Summary from the state files just written.
  local ok=0 total=${#SELECTED[@]}
  for i in "${SELECTED[@]}"; do
    u=$(plan ".mailboxes[$i].source_user")
    st=$(yq -r '.status // ""' "$MIG/state/$PHASE_DIR/$u.json" 2>/dev/null || true)
    [[ $st == ok ]] && ((ok += 1))
  done
  printf '%s %s finished: %d/%d mailbox(es) ok\n' "$(now_iso)" "$PHASE" "$ok" "$total"
  ((ok == total))
}

# --- status -------------------------------------------------------------------

fmt_duration() {
  local s=$1
  [[ $s =~ ^[0-9]+$ ]] || { printf -- '-'; return; }
  printf '%dh%02dm%02ds' $((s / 3600)) $((s % 3600 / 60)) $((s % 60))
}

cmd_status() {
  local -a running=()
  while (($#)); do
    case "$1" in
      --running) running+=("${2:?}"); shift 2 ;;
      *) die "status: unknown option $1" ;;
    esac
  done
  local now i u ph f
  now=$(now_epoch)
  {
    printf 'MAILBOX\tPHASE\tSTATE\tEXIT\tXFER\tERRORS\tSRC MSGS\tDST MSGS\tMISSING\tDURATION\tSTARTED\n'
    for ((i = 0; i < MB_COUNT; i++)); do
      u=$(plan ".mailboxes[$i].source_user")
      local any=0
      for ph in initial delta initial-dry delta-dry; do
        f="$MIG/state/$ph/$u.json"
        [[ -f $f ]] || continue
        any=1
        local st rc rcn se ee xf er sm dm miss started
        { read -r st; read -r rc; read -r rcn; read -r se; read -r ee; read -r xf; read -r er; read -r sm; read -r dm; read -r miss; read -r started; } < <(
          yq -r '[.status, (.exit_code // "-"), (.exit_name // ""), .started_epoch, (.ended_epoch // ""),
                 (.stats_best_effort.transferred // "-"), (.stats_best_effort.errors // "-"),
                 (.stats_best_effort.src_msgs // "-"), (.stats_best_effort.dst_msgs // "-"),
                 (.stats_best_effort.in_src_not_in_dst // "-"), .started] | .[]' "$f")
        if [[ $st == running ]]; then
          local alive=0 r
          for r in "${running[@]}"; do [[ $r == "${ph%-dry}" ]] && alive=1; done
          ((alive)) || st=interrupted
          ee=$now
        fi
        [[ -n $ee ]] || ee=$now
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$u" "$ph" "$st" \
          "$rc${rcn:+ $rcn}" "$xf" "$er" "$sm" "$dm" "$miss" "$(fmt_duration $((ee - se)))" "$started"
      done
      ((any)) || printf '%s\t-\tnot run\t-\t-\t-\t-\t-\t-\t-\t-\n' "$u"
    done
  } | print_table
  printf '\nNumbers after EXIT are parsed best-effort from the imapsync logs (logs/<phase>/<mailbox>.log);\n'
  printf 'the log is the source of truth. MISSING = "Messages found in host1 not in host2".\n'
}

# ---------------------------------------------------------------------------

main() {
  local cmd=${1:-}
  shift || true
  case "$cmd" in
    receive-passphrase) cmd_receive_passphrase ;;
    validate | secrets | check | run | status)
      local name=${1:-}
      [[ -n $name ]] || die "$cmd: missing migration name"
      shift
      load_config "$name"
      case "$cmd" in
        validate) cmd_validate "$@" ;;
        secrets) cmd_secrets "$@" ;;
        check) cmd_check "$@" ;;
        run) cmd_run "$@" ;;
        status) cmd_status "$@" ;;
      esac
      ;;
    *) die "usage: runner.sh {validate|secrets|check|run|status} <name> ... | receive-passphrase" ;;
  esac
}

main "$@"
