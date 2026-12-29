# Changelog
All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]
### Removed
- Payload Format setting; the full payload is always sent, with patron contact fields where Minimal was saved.

## [1.0.14] - 2026-12-21
### Changed
- Webhook notices queued from the staff interface or OPAC are held and sent by the next cron run, so a slow webhook never delays a page.
- The OAuth token is reused until it expires instead of being requested on every run.
- The OAuth token request gives up after 10 seconds instead of 30.

### Fixed
- A run with nothing to send no longer requests an OAuth token.
- Sending one message (password reset, 2FA code) no longer reads the whole message queue to expire old held messages.

## [1.0.13] - 2026-12-17
### Fixed
- Messages a run did not take are held for the next run, so Koha does not send their raw YAML.
- `--exclude-code`, and a send for one patron, apply to the plugin.
- `--limit` takes the oldest messages first.

## [1.0.12] - 2026-12-17
### Changed
- Rejected webhook credentials hold the message for the next run.
- Unsendable and API-reported failed messages end as `deleted` with a failure code.

### Fixed
- Run log no longer replaces Koha's own logging in web workers.
- A `/` in the library name no longer stops every run.
- Test mode no longer changes messages.

## [1.0.11] - 2026-12-16
### Security
- Inbound API routes require a logged in user with the `edit_notices` permission.
- Configuration form posts with a CSRF token; a GET no longer saves settings.
- Configuration template filters every variable.
- Changing the token endpoint host requires re-entering the client secret.
- Full payload sends allow-listed fields only; patron `account_balance` dropped.
- Archive stores message ids only, with `0600` files; upgrade strips older archives.
- Token endpoint and webhook URLs must use `https://`.
- OAuth failure messages omit the response body.
- Uninstall removes the `WebhookCredentials` system preference.

### Changed
- Skip-overdue-calls option skips only overdue calls, not every phone notice.
- Webhook server errors, timeouts and rate limits hold the message for the next run instead of failing it.
- Messages queued more than 5 days ago are no longer retried (`WEBHOOK_EXPIRED`).

### Fixed
- Two runs, or a run longer than an hour, no longer send the same message twice.
- Install and upgrade on Koha main, which reloads the plugin package.
- Messages held for the next run when the token request fails; stale claims retried after an hour.
- Undecryptable credentials no longer crash the configuration page.
- Configuration page shows validation errors and saves nothing when they fail.
- Configuration page warns about plain text `koha-conf.xml` credentials.
- Saving `koha-conf.xml` credentials no longer requires retyping the secret.
- Masked client secret displays as bullets, not garbled characters.
- Messages without webhook YAML record why in `failure_code`.
- Skip-overdue-calls option works on Koha 26.06+.
- Archive cleanup deletes only files the plugin wrote.

## [1.0.10] - 2026-12-10
### Changed
- Minimum Koha version of the kpz is pinned to 25.05.00.

## [1.0.9] - 2026-08-05
### Fixed
- Multi-item CHECKIN notices send one entry per returned item, not only the first.

### Added
- `old_checkouts` plural header for CHECKIN templates.

## [1.0.8] - 2026-07-13
### Added
- Payloads over 3MB are gzip-compressed and sent as `application/octet-stream`, so
  the webhook doesn't send enormous payloads. Smaller payloads are
  unchanged (plain JSON).

## [1.0.7] - 2026-06-23
### Fixed
- Prefixed plugin API `operationId`s (`WebHookUpdateMessageStatus`,
  `WebHookUpdateMessageContent`) to avoid collisions with other plugins/core
  routes sharing the generic `updateMessageStatus` / `updateMessageContent` names.

## [1.0.6] - 2026-06-17
### Fixed
- **Client secret no longer clobbered on save.** The configure form pre-fills the
  secret field with a masked placeholder (`••••••••••••`), never the real secret.
  Saving the form while changing any unrelated setting (archive dir, payload
  format, the skip-overdue toggle) submitted that placeholder back, and the save
  path stored it verbatim — overwriting the real `client_secret` with the mask and
  breaking OAuth2 authentication. Submissions equal to the placeholder (or empty)
  are now treated as "unchanged" and the stored secret is preserved. A genuinely
  retyped secret still replaces the old one.

## [1.0.5] - 2026-06-02
### Added
- Cancellation reason description included in hold data sent to the webhook.

### Fixed
- Strip pound (`#`) comments and wrapped continuation lines from notice YAML before
  parsing, so commented-out content no longer corrupts the payload.

## [1.0.4] - 2026-05-01
### Fixed
- Correct formatting of checkout digest (DGST) notices.
- README clarifications for notice types and digest shapes.

## [1.0.3] - 2026-04-28
### Added
- YAML parsing and merging for digest notices (`HOLDDGST`, `PREDUEDGST`, `DUEDGST`,
  `AUTO_RENEWALS_DGST`), with documented YAML structure and hold/checkout merging.

### Fixed
- Handle newline breaks in digest notices that previously broke parsing.

## [1.0.2] - 2026-02-20
### Fixed
- Do not attempt to decrypt credentials when none are configured.
- Do not re-decode an already-unmarshalled credentials syspref (decryption bug).

## [1.0.1] - 2026-01
### Added
- OAuth2 credential configuration form in the plugin settings.
- Secure, encrypted credential storage via `Koha::Encryption` (AES-256) as an
  encrypted system preference, replacing plain-text storage in koha-conf.xml.
- Automatic migration of credentials from koha-conf.xml on install/upgrade.

## [1.0.0] - 2025-12-03
### Changed
- **BREAKING**: Restructured the MessageBee plugin into a generic
  WebhookNotifications plugin — replaced SFTP upload with an OAuth2 + HTTP webhook
  (REST) transport, changed the YAML trigger to `webhook: yes`, and renamed the
  API namespace to `/webhook_notifications/`.

### Added
- Configurable payload format (full enriched data or minimal IDs only).
- Optional `customer-id` header support.
