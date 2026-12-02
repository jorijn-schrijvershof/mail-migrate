# mailmigrate

A small wrapper around [imapsync](https://imapsync.lamiral.info/) for moving client mailboxes
(often Gmail / Google Workspace) to a cPanel/Dovecot server. One YAML file describes one
migration; passwords are stored encrypted next to it; runs are detached containers that survive
closing the SSH session.

```
./mailmigrate secrets migrations/klant-x/klant-x.yaml   # store passwords (encrypted)
./mailmigrate check   migrations/klant-x/klant-x.yaml   # logins + sizes
./mailmigrate initial migrations/klant-x/klant-x.yaml   # full copy, detached
./mailmigrate status  migrations/klant-x/klant-x.yaml
./mailmigrate delta   migrations/klant-x/klant-x.yaml   # after the MX switch
```

The host needs only bash, coreutils and docker. Everything else (imapsync, yq, gpg, the runner)
is in the image `ghcr.io/jorijn-schrijvershof/mail-migrate`, built and tested by GitHub Actions.

Contents: [How it works](#how-it-works) · [Install on TrueNAS SCALE](#install-on-truenas-scale) ·
[Commands](#commands) · [The migration file](#the-migration-file) · [Runbook](#runbook) ·
[Gmail](#gmail-and-google-workspace) · [Status and logs](#status-and-logs) ·
[Troubleshooting](#troubleshooting) · [Threat model](#threat-model) · [Updating](#updating) ·
[Development](#development) · [License](#license)

## How it works

```
NAS (bash + docker only)                    container (read-only root, no capabilities)
─────────────────────────                   ─────────────────────────────────────────────
./mailmigrate initial x.yaml
  ├─ docker run --rm  … validate            → YAML checked, nothing contacted
  ├─ prompt: passphrase (hidden)
  ├─ docker run -d --name mailmigrate-x-initial … run
  └─ docker exec -i … receive-passphrase ──→ FIFO on tmpfs → gpg decrypts x.secrets.gpg
     (passphrase on stdin)                     per mailbox, up to options.parallel at a time:
     ←── "OK unlocked" / "ERR wrong …"           passfiles on tmpfs (0600) → imapsync
                                                 → logs/initial/<mailbox>.log
                                                 → state/initial/<mailbox>.json
                                                 passfiles removed (also on failure / stop)
```

- **The container name is the lock.** `mailmigrate-<name>-initial` / `-delta` can exist only
  once, and the launcher refuses to start a phase while the other one runs: two imapsync
  processes writing to the same mailbox can create duplicates.
- **Detached** (`docker run -d`): dockerd owns the process, so logging out of SSH does not stop
  it. A NAS reboot does; `status` then shows `interrupted` and you resume with `--only-failed`.
  There is deliberately no restart policy: every run needs the passphrase, typed by you.
- **Files** live in one directory per migration:

  ```
  migrations/klant-x/
    klant-x.yaml               the migration (mounted read-only into the container)
    klant-x.secrets.gpg        passwords, encrypted (gpg, AES-256-OCB)
    logs/<phase>/<mailbox>.log imapsync's log (previous run kept as <mailbox>.<time>.log)
    logs/<phase>/runner.log    what the runner did
    state/<phase>/<mailbox>.json  exit code, times, imapsync version, image digest, numbers
  ```

## Install on TrueNAS SCALE

TrueNAS SCALE 24.10 and later use Docker; the daemon runs once an apps pool is configured
(Apps → Configuration → Choose Pool). Nothing is installed on the host itself.

1. **Clone the repo** onto a dataset, as your admin user:

   ```bash
   cd /mnt/tank/admin            # any dataset you like
   git clone https://github.com/jorijn-schrijvershof/mail-migrate.git
   cd mail-migrate
   ```

   Migrations go in `migrations/` inside the clone (ignored by git). If the dataset is mounted
   `noexec`, run `bash mailmigrate …` instead of `./mailmigrate …`.

2. **Log in to GHCR** (only while the repository/package is private). Create a *classic*
   personal access token with only `read:packages` (GHCR does not accept fine-grained tokens), then:

   ```bash
   sudo docker login ghcr.io -u <github-user>
   ```

   Paste the token at the password prompt; it is stored in `/root/.docker/config.json`.
   See [GitHub: working with the Container registry](https://docs.github.com/en/packages/working-with-a-github-packages-registry/working-with-the-container-registry).

3. **Pull the image** the launcher is pinned to (the `DEFAULT_IMAGE` line at the top of
   `./mailmigrate`). The launcher never pulls by itself, so a run cannot silently change image:

   ```bash
   sudo docker pull ghcr.io/jorijn-schrijvershof/mail-migrate:1.0
   ```

4. **Set your destination** in `defaults.yaml` (`destination.host`: your cPanel/Dovecot
   hostname, the name on its TLS certificate).

The launcher calls `sudo docker`. Elsewhere (a Mac with Docker Desktop, or a user in the
`docker` group) use `DOCKER=docker ./mailmigrate …`.

## Commands

| Command | Passphrase | What it does |
|---|---|---|
| `secrets <file> [--reset <user>]…` | yes | Creates or updates `<name>.secrets.gpg`. Asks only for mailboxes without passwords (or the `--reset` ones), offers to drop entries no longer in the YAML. The first time it asks for a new passphrase twice (min. 12 characters). |
| `check <file>` | yes | Logs in on both sides for every mailbox and lists source folder sizes. Foreground; exit 1 if any login fails. |
| `initial <file> [opts]` | yes | Full copy, detached. |
| `delta <file> [opts]` | yes | Same, but only messages younger than `delta.maxage_days` (fast). |
| `status <file>` | no | Per mailbox and phase: state, exit code, numbers, duration. |
| `logs <file> [<mailbox>]` | no | Follows the running phase (runner output, or one mailbox's imapsync log); otherwise shows the last lines. Ctrl-C stops following, not the run. |
| `stop <file>` | no | Stops the running phase (`docker stop`, imapsync gets 30 s). |
| `purge <file>` | no | Deletes the YAML, secrets, logs and state after you type the migration name. |

Options for `initial` / `delta`:

- `--mailbox <user>` (repeatable) only these mailboxes (by `source_user`).
- `--only-failed` only mailboxes whose last run of this phase was not `ok` (including never run).
- `--dry` imapsync `--dry`: shows what it would do, changes nothing. Logs and state go to
  `logs/<phase>-dry/` and `state/<phase>-dry/`, so a dry run never counts as a real one.

## The migration file

See [`example.migration.yaml`](example.migration.yaml) for every key, with comments. In short:

```yaml
version: 1
name: klant-x                    # = file name = directory name
defaults:
  source: {host: imap.gmail.com} # preset auto-detects Gmail
mailboxes:
  - source_user: info@klant.nl
  - source_user: jan@klant.nl
    dest_user: jan.jansen@klant.nl
```

- **Precedence:** `defaults.yaml` < the file's `defaults:` < the mailbox. Maps merge key by key;
  **lists replace** (a mailbox's `exclude` replaces the default list, it does not add to it).
- **Strict:** unknown keys, wrong types and anything password-like are errors, reported all at
  once before anything is contacted.
- **TLS:** certificates and host names are verified by default (imapsync itself does not
  verify). `tls_verify: false` per side is the escape hatch for a server whose certificate does
  not match, and is a conscious decision for that one host.
- **`extra_args`** are passed to imapsync verbatim, last. Options that would break the tool's
  guarantees (passwords, hosts/users, logging, `--dry`, `--maxage`, `--gmail*`, …) are refused.
- [`skill/SKILL.md`](skill/SKILL.md) is a Claude skill that drafts the YAML for a new client
  and looks up provider IMAP settings; it never handles passwords.

## Runbook

The source keeps working during the whole migration; nothing is deleted there.

1. **A week or more before the cutover:** create the cPanel mailboxes, write the YAML,
   `secrets`, then `check`. Fix every login before going further. `check` also shows the size:
   decide now how long the initial copy will take (see [Gmail](#gmail-and-google-workspace)).
2. **Days before:** `initial`. Large Gmail accounts can take days; start early. Check with
   `status`; resume anything not `ok` with `initial <file> --only-failed`. A second `initial`
   copies only what is new, so running it again close to the cutover is cheap.
3. **24–48 hours before:** lower the TTL of the MX (and autodiscover/autoconfig) records to
   300 s, so the switch propagates fast.
4. **Cutover:** switch MX to the new server. Mail now arrives at the destination; the source
   still gets stragglers from resolvers with old records.
5. **Right after:** `delta`. Copies everything that arrived at the source since the initial
   (within `maxage_days`, default 14). Point the client's mail apps to the new server.
6. **Keep the source for a few days** (accounts and passwords unchanged): late deliveries and
   mail sent from phones that still use the old account end up there.
7. **Final `delta`** a few days later. Check `status` (MISSING should be 0).
8. **`purge`** when the client confirms all is well. Logs contain mail metadata (addresses,
   folder names), so do not keep them longer than needed. Then cancel the source accounts.

## Gmail and Google Workspace

**Access:** IMAP with an [app password](https://support.google.com/accounts/answer/185833)
(needs 2-Step Verification; spaces in the 16-character password are removed automatically).
Google no longer accepts the normal account password over IMAP. In Workspace an admin can
disable IMAP or app passwords for the organization; `check` then fails with an AUTH error.
In Gmail settings, **All Mail must be "Show in IMAP"** (Settings → Labels), or archived mail
without labels is not visible; `check` warns when it finds no All Mail folder.

**Labels are not folders.** Over IMAP Gmail shows each label as a folder and every message
also in *All Mail*. Copying every folder would duplicate a message once per label. mailmigrate
copies **each message once**, into the first folder it is synced in:

1. `INBOX`
2. the Sent folder
3. all other labels, sorted by name (A–Z; capitals before lowercase)
4. All Mail last: only messages that had no other label (archived mail) end up there

The order is derived from the folders' special-use flags, so it works whatever the account's
language is (`[Gmail]/Alle berichten`, `[Gmail]/Verzonden berichten`, …). imapsync's own
`--gmail1` uses English names and gets this wrong on a Dutch account: Sent and some labels end
up empty (the test suite has a Dutch fake Gmail account to prove it).

**What the client sees afterwards:**

| In Gmail | On the new server |
|---|---|
| Inbox (all tabs: Primary, Promotions, …) | INBOX. Tabs are not visible over IMAP. |
| Sent, Drafts, Trash | Sent, Drafts, Trash |
| Label "Facturen" | Folder "Facturen" (nested labels become subfolders) |
| A message in Inbox *and* labelled "Facturen" | Only in INBOX |
| A message with two labels | Only in the label that sorts first |
| Archived, no label (All Mail only) | Folder "All Mail" (localized: "Alle berichten") |
| Starred | The message is flagged (the star) in its folder; no "Starred" folder |
| Important | Not copied as a folder; Gmail-only concept |
| Spam | Not copied |
| Chats | Not copied (imapsync cannot transfer them correctly) |
| Read/unread, flags, dates | Kept |

Tell the client before the migration: "labels become folders, and a message that had several
labels is in one of those folders".

**Throttling:** Google allows about 2.5 GB/day of IMAP downloads per account and disconnects
("BYE") when exceeded. The preset copies the first 3 GB at full speed, then slows to 300 kB/s
(imapsync's empirical values, see the
[imapsync Gmail FAQ](https://imapsync.lamiral.info/FAQ.d/FAQ.Gmail.txt)). Plan on
`size in GB / 2.5` days for a big mailbox. After a disconnect, `initial --only-failed`
continues where it stopped (messages already copied are skipped).

## Status and logs

```
MAILBOX        PHASE    STATE   EXIT                XFER  ERRORS  SRC MSGS  DST MSGS  MISSING  DURATION  STARTED
info@klant.nl  initial  ok      0 EX_OK             4521  0       4521      4521      0        2h13m05s  2026-12-02T10:22:02Z
jan@klant.nl   initial  errors  111 EX_WITH_ERRORS  8890  3       8893      8890      3        5h02m11s  2026-12-02T10:22:02Z
```

- **STATE** comes from imapsync's exit code: `ok` (0), `errors` (111: finished, some messages
  failed), `failed` (anything else), `stopped` (by `stop`), `running`, or `interrupted` (state says
  running but the container is gone: NAS reboot or docker restart).
- **XFER, ERRORS, SRC/DST MSGS, MISSING** are parsed from the final statistics block of the
  imapsync log, **best effort**: the wording of that block is not a stable interface. The log is
  the source of truth. MISSING is imapsync's "Messages found in host1 not in host2".
- The state file records the image digest; `initial`/`delta` warn when the image differs from an
  earlier run of the same migration.

## Troubleshooting

The five failures you will meet most (EXIT column in `status`, details in the mailbox's log):

1. **`16 EX_AUTH`, `161`/`162` (auth failure host1/host2), or `AUTH-FAIL` in `check`.**
   Wrong password, or for Gmail: no app password, IMAP disabled by the Workspace admin, or
   2-Step Verification off. cPanel users log in with the full address. Fix the password with
   `secrets <file> --reset <user>`.
2. **`10`, `101`/`102` (connection failure host1/host2), `12 EX_TLS`, or `CONN-FAIL`.**
   Wrong host or port, a firewall, or **certificate verification**: the host name in the YAML
   must be a name on the server's certificate (use the server's own name, e.g.
   `server123.hoster.nl`, instead of `mail.klant.nl` if the certificate does not cover that).
   Only if the server really has no valid certificate: `tls_verify: false` for that side.
3. **`111 EX_WITH_ERRORS` with `BYE`, "Session expired" or "Too many simultaneous connections"
   in the log (Gmail).** Gmail's daily download limit, or its limit of 15 IMAP connections per
   account (the client's own phones and mail apps count too). Wait (the download limit is per
   24 h), then `initial <file> --only-failed`.
4. **`113 EX_OVERQUOTA`.** The cPanel mailbox is full. Raise the quota in cPanel to more than
   the source size (`check` shows it), then run the phase again with `--only-failed`.
5. **`114` (APPEND) or `111` with "Error appending" / "message too big".** The destination
   refuses single messages, usually because of a size limit or a malformed message. The log
   names folder and UID. Raise the limit if you can; otherwise tell the client which messages
   did not move (they stay in the source).

Also: **`interrupted`** (NAS rebooted) → run the phase again with `--only-failed`.
**"exists but is not running"** → a leftover container from a crash: `sudo docker rm <name>`.

## Threat model

What this protects: the clients' mailbox passwords and your passphrase, against the realistic
ways they leak in a setup like this: logs, shell history, process lists, `docker inspect`,
backups and snapshots of the dataset, and a misconfigured TLS connection.

- **At rest:** passwords exist only in `<name>.secrets.gpg`: gpg symmetric encryption,
  AES-256 in OCB mode (authenticated: a modified file is rejected, not decrypted to garbage),
  key derived from the passphrase with iterated and salted S2K (SHA-512, maximum work factor:
  65 MB hashed per attempt). gpg instead of `age`:
  gpg reads the passphrase from a file descriptor (`--passphrase-fd`), `age` only from a TTY,
  and is in Debian's main archive. ZFS snapshots and backups of the dataset contain only this
  ciphertext.
- **The passphrase** is typed into a hidden prompt, goes to the container on the stdin of
  `docker exec` and through a FIFO (a kernel pipe, not a file) to gpg on fd 3. It is never in
  argv, environment, `docker inspect`, a file, or a log, and gpg's agent cache is disabled.
  A wrong passphrase stops the run before any IMAP connection.
- **During a run** passwords exist in the runner's memory and in one passfile per running
  mailbox on a tmpfs (RAM, mode 0600, removed when the mailbox finishes, fails, or is stopped;
  the tmpfs disappears with the container). imapsync reads them with `--passfile1/2`; they are
  never on its command line. imapsync logs are written without passwords.
- **Container:** read-only root filesystem, all capabilities dropped, `no-new-privileges`,
  runs as your uid, sees only its migration directory.
- **TLS** is verified (certificate chain and host name) unless you turn it off per side.
- **Tests:** the e2e suite greps logs, state, YAML, `docker inspect` and `/proc` of the running
  container for every password and the passphrase.

What it does **not** protect against:

- **Root on the NAS, or anyone in the docker group** (equivalent to root): they can read the
  container's memory and tmpfs during a run, or log your keystrokes. Keep the NAS admin-only.
- **Swap:** tmpfs pages can be swapped to disk under memory pressure if the host has swap
  (`swapon --show`).
- **A weak passphrase** against offline guessing of a copied `.secrets.gpg`. Use a long one
  from your password manager.
- **A compromised image or upstream** (Debian, imapsync, yq). Mitigations: base image pinned
  by digest, imapsync and yq pinned by version and SHA-256, actions pinned by commit, image
  built only by CI from this repository.
- **The mail itself and its metadata:** logs contain addresses and folder names, and imapsync
  handles every message in memory. `purge` when done.

## Updating

The launcher pins one image (`DEFAULT_IMAGE` in `./mailmigrate`), a minor version such as
`1.0`. CI rebuilds `1.0` weekly with current Debian security updates; `1.0.3` and `sha-…` tags
never change.

```bash
git pull                                                    # new launcher, maybe a new pin
sudo docker pull ghcr.io/jorijn-schrijvershof/mail-migrate:1.0   # the version in DEFAULT_IMAGE
```

Do not update between the `initial` and the last `delta` of a running migration unless you
need a fix: the same imapsync version for every phase gives comparable results. The launcher
warns when the image differs from an earlier run. `MAILMIGRATE_IMAGE=<ref>` overrides the pin
for one command.

**Releasing** (maintainer): push a tag `vX.Y.Z`. CI tests and publishes `X.Y.Z`, `X.Y` and (if it
is the newest release) `latest`; bump `DEFAULT_IMAGE` when the minor version changes. The first
time, check the package's visibility on GitHub (Packages → mail-migrate → Package settings):
new packages start private.

## Development

```bash
test/run.sh                                   # builds mailmigrate:test, runs the e2e suite
MAILMIGRATE_IMAGE=mailmigrate:dev test/run.sh # with an image you already built
shellcheck mailmigrate runner/runner.sh test/run.sh .github/image-tags.sh
```

`test/run.sh` starts three throwaway Dovecot servers (`test/compose.yaml`: a generic source, a
Dutch-language fake Gmail with `[Gmail]/…` special-use folders, a cPanel-like destination with
the `INBOX.` prefix), seeds a few hundred messages (nested and non-ASCII folders, a 5 MiB
attachment, drafts without Message-Id) and runs the real launcher: secrets, check, wrong
passphrase, missing secret, initial, a second initial that copies nothing, delta, TLS
verification, the leak grep, and purge. It asserts per-folder message counts on the destination.
It needs bash (3.2 is fine) and docker with compose; `DOCKER="sudo docker"` works too.

Layout:

| Path | |
|---|---|
| `mailmigrate` | host launcher (bash, docker) |
| `runner/runner.sh` | everything inside the container |
| `presets/*.args` | imapsync options per source type, with the reasoning |
| `defaults.yaml`, `example.migration.yaml` | configuration |
| `Dockerfile` | the runner image (Debian trixie, pinned) |
| `.github/workflows/build.yml` | shellcheck → build + e2e on amd64 and arm64 → push to GHCR |
| `test/` | e2e suite |
| `skill/SKILL.md` | Claude skill: draft the YAML for a new migration |

## License

[MIT](LICENSE) for the files in this repository. The container image also contains third-party
software under its own license: [imapsync](https://imapsync.lamiral.info/) (NOLIMIT license),
[yq](https://github.com/mikefarah/yq) (MIT), and Debian packages (various free licenses).
