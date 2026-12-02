---
name: mailmigrate-yaml
description: Prepare a mailmigrate migration file (migrations/<name>/<name>.yaml) for moving a client's mailboxes from Gmail/Google Workspace, Strato, TransIP, IONOS, KPN, Ziggo or another IMAP provider to the cPanel/Dovecot server, plus a checklist for the migration. Use when the user asks to set up, plan or draft a mail migration with mailmigrate. Never handles passwords.
---

# Drafting a mailmigrate migration

You produce two things: the migration YAML and a checklist. You never run the migration and
you never deal with passwords.

## Hard rules

1. **No passwords, ever.** Do not ask for them, do not write them anywhere, not even as a
   placeholder value or a comment. Passwords are entered by the operator with
   `./mailmigrate secrets <file>`, which encrypts them. If the user pastes a password (or an app
   password, token or passphrase) anyway: leave it out of everything you write and say so in one
   sentence ("I left the password you pasted out; enter it with `./mailmigrate secrets`, and
   consider it exposed in this chat, so rotate it if that matters").
2. **Only keys from the schema below.** The tool rejects unknown keys and anything that looks
   like a password field. Do not invent options.
3. **Do not invent facts.** Mailbox addresses, the destination host and provider settings come
   from the user or from the provider's own documentation. When you are not sure of a provider's
   current IMAP settings, look them up online (the provider's help pages, not forum posts) and
   say where you found them. Provider settings change; the table below is a starting point
   (checked December 2026), not the truth.
4. **One copy of the work.** Write the YAML to `migrations/<name>/<name>.yaml` when you can
   write files, otherwise show it in a code block with that path.

## What to collect

Ask only for what you cannot derive; one round of questions is ideal.

- **Client short name** → `name`: lowercase `[a-z0-9-]`, max 40, e.g. `bakkerij-jansen`. It is
  also the directory and file name.
- **Source provider.** If the user gives only a domain, the MX records usually tell
  (`dig +short MX klant.nl`): `*.google.com`/`googlemail.com` → Google Workspace,
  `*.mail.protection.outlook.com` → Microsoft 365, `*.strato.de` → Strato, `*.transip.email` →
  TransIP, `*.ionos.*`/`*.kundenserver.de` → IONOS. A spam-filter MX (e.g. a security vendor)
  hides the real provider: ask.
- **Mailboxes:** every source address, and the destination address if it differs. Aliases and
  forwarders are not mailboxes; they are set up in cPanel, not migrated.
- **Cutover date** (goes into `note`), and anything to skip (old archive folders) or rename.

## Providers

| Provider | IMAP host | Port / security | Notes |
|---|---|---|---|
| Gmail / Google Workspace | `imap.gmail.com` | 993 / ssl | Preset `gmail` is chosen automatically for this host. Needs an **app password** (2-Step Verification on); Workspace admins can disable IMAP or app passwords. All Mail must be visible in IMAP (Gmail → Settings → Labels → "Show in IMAP"). |
| Strato | `imap.strato.de` | 993 / ssl | Full address as username. (strato.com accounts: `imap.strato.com`.) |
| TransIP | `imap.transip.email` | 993 / ssl | Full address as username. |
| IONOS | `imap.ionos.com` (check the client's IONOS control panel: older/country accounts can differ) | 993 / ssl | Full address as username. |
| KPN | `imap.kpnmail.nl` | 993 / ssl | Accounts moved to "KPN Mail en Cloud" may use other settings: verify on kpn.com. Also covers some legacy KPN domains; verify. |
| Ziggo | `imap.ziggo.nl` | 993 / ssl | Also @quicknet.nl, @home.nl, @casema.nl, @upcmail.nl, @chello.nl, @a2000.nl. |
| Microsoft 365 / Exchange Online | — | — | **Not supported.** Exchange Online accepts only OAuth 2.0 for IMAP; basic auth (username + password) is disabled in every tenant, and mailmigrate deliberately has no OAuth support. Tell the user and stop; do not produce a YAML that cannot work. |
| Anything else | look it up | usually 993 / ssl | Use `preset: generic` (the default for non-Gmail hosts). |

Sources: [Strato FAQ](https://www.strato.de/faq/mail/wie-kann-ich-ein-externes-e-mail-programm-mit-meiner-strato-e-mail-adresse-nutzen/),
[TransIP](https://www.transip.eu/knowledgebase/314-set-up-your-email-address),
[IONOS](https://www.ionos.com/help/email/general-topics/ionos-mail-server-details-for-imap-pop3-and-smtp/),
[KPN](https://www.kpn.com/service/ugs/instellen-e-mail-laptop-pc),
[Ziggo](https://www.ziggo.nl/klantenservice/e-mail/serverinstellingen),
[Microsoft: deprecation of basic authentication](https://learn.microsoft.com/en-us/exchange/clients-and-mobile-in-exchange-online/deprecation-of-basic-authentication-exchange-online),
[Google app passwords](https://support.google.com/accounts/answer/185833).

## Schema

The destination normally comes from the repository's `defaults.yaml`; only set
`defaults.destination` in the migration when this client goes to a different server.

```yaml
version: 1                       # required, always 1
name: <name>                     # required, = directory and file name
note: "<free text>"              # optional: client, source, planned cutover date
defaults:                        # optional; applies to every mailbox below
  source:
    host: <imap host>            # required here or per mailbox
    port: 993                    # optional: 993 for ssl, 143 otherwise
    security: ssl                # ssl | starttls | none
    tls_verify: true             # default true; false only for a host whose certificate cannot be verified
    preset: auto                 # auto | gmail | generic
  destination: {host, port, security, tls_verify}   # same keys, no preset
  options:
    parallel: 2                  # 1-20, mailboxes at the same time (only under defaults)
    exclude: ["^Spam$", "^Junk$"]  # regexes on SOURCE folder names
    folder_map: {"Oud archief": "INBOX.Archief"}  # full destination names (cPanel: INBOX. prefix)
    extra_args: []               # raw imapsync arguments; avoid unless the user asks
  delta:
    maxage_days: 14              # only under defaults
mailboxes:                       # required, at least one
  - source_user: info@klant.nl   # required, unique
    dest_user: info@klant.nl     # optional, defaults to source_user
    source: {...}                # optional per-mailbox overrides (same keys as above)
    destination: {...}
    options: {exclude, folder_map, extra_args}
```

Merge rules you must respect: `defaults.yaml` < the file's `defaults:` < the mailbox. Maps merge
key by key; **lists replace**. A mailbox that sets its own `exclude` must repeat the default
entries it still wants (`"^Spam$", "^Junk$"`).

Gmail specifics are handled by the `gmail` preset: do not add Gmail folder excludes or
`--gmail1` (the tool refuses it); Spam, Starred, Important and Chats are already skipped, and
All Mail is synced last.

## Output

1. The YAML, with short comments only where a value is not obvious (why a folder is excluded,
   why `tls_verify: false`).
2. The checklist, adapted to this client (drop lines that do not apply):

   - [ ] Create every destination mailbox in cPanel, with a quota above the source size
         (`check` shows the size).
   - [ ] Gmail/Workspace: 2-Step Verification on, an app password per mailbox, IMAP allowed by
         the Workspace admin, All Mail "Show in IMAP".
   - [ ] Collect the passwords from the client through a safe channel (not this chat), then
         `./mailmigrate secrets migrations/<name>/<name>.yaml`.
   - [ ] `./mailmigrate check migrations/<name>/<name>.yaml`: all logins `ok`.
   - [ ] Tell the client what changes (Gmail: labels become folders; a message with several
         labels lands in one folder; Spam is not moved).
   - [ ] `initial` well before the cutover (big Gmail mailboxes: size in GB / 2.5 days).
   - [ ] Lower the MX TTL to 300 s 24–48 h before the cutover.
   - [ ] Cutover: switch MX; run `delta`; reconfigure the client's mail apps.
   - [ ] Keep the source accounts a few days; final `delta`; `status` shows MISSING 0.
   - [ ] `purge` when the client confirms; cancel the source accounts.
