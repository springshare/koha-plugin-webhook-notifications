# Webhook Notifications plugin for Koha

This plugin enables Koha to forward message/notice data to a webhook endpoint for processing and sending via external services.

## Features

- OAuth2 authentication (client credentials flow)
- Configurable payload format (full enriched data or minimal IDs)
- Support for all Koha notice types
- Optional inbound API for asynchronous webhook workflows
- Archive/logging for debugging

## Downloading

From the [release page](https://github.com/springshare/koha-plugin-webhook-notifications/releases) you can download the latest release in `kpz` format.

## Installation

This plugin requires no special installation beyond the standard Koha plugin installation process.

## Configuration

### Credentials

Set the OAuth2 credentials in the plugin's configuration page. Both URLs must use `https://`. For backward compatibility they can also be set in `koha-conf.xml`; the configuration page then warns that they are in plain text, and saving it stores them encrypted.

| koha-conf.xml setting | Description |
|----------|-------------|
| `webhook_auth_url` | OAuth2 token endpoint (e.g., AWS Cognito) |
| `webhook_client_id` | OAuth2 client ID |
| `webhook_client_secret` | OAuth2 client secret |
| `webhook_notice_url` | Webhook endpoint URL for sending notices |
| `webhook_customer_id` | Optional. Sent in the `customer-id` header (required by some APIs) |

### Optional koha-conf.xml Settings

| Setting | Description | Default |
|----------|-------------|---------|
| `webhook_archive_path` | Default directory for run logs and the ids of sent messages | `/var/lib/koha/<instance>/webhook_notifications_archive` |
| `webhook_test_mode` | Set to `1` to generate JSON without sending or updating message status | Not set |
| `webhook_verbose` | Set to `1` for verbose logging output | Not set |

### Cron job

Run `process_message_queue.pl` with a `--where` that keeps webhook notices from Koha itself:

```
process_message_queue.pl --where "content NOT LIKE '%webhook: yes%'"
```

The plugin ignores `--where`, so it still sends them, and the cron job never sends their raw YAML to a patron. This matters most in test mode, which leaves the notices pending. `--type`, `--code`, `--exclude-code` and `--limit` apply to the plugin as usual.

Without it, Koha sends whatever is still pending when the plugin returns, so the plugin holds the messages it did not take (over `--limit`, queued while it was sending, or after an error) as `WEBHOOK_RETRY` for the next run.

Only the cron job sends to the webhook. Koha also sends some messages straight from the staff interface and OPAC as they are queued, such as password resets. The plugin holds a webhook notice queued that way as `WEBHOOK_RETRY`, and the next cron run sends it.

### Plugin Configuration (Admin UI)

Additional settings are available in the Koha plugin configuration:

- **Payload Format**: Choose between full enriched data or minimal IDs only
- **Archive Directory**: Override the default archive path
- **Skip Overdue Calls**: Option to skip phone calls for overdues if patron has email/SMS

## Security

- Credentials are encrypted with Koha's encryption system (AES-256) in the `WebhookCredentials` system preference, which uninstalling the plugin removes. `koha-conf.xml` credentials are migrated to it on install and upgrade. The client secret is never sent back to the browser.
- The configuration form posts with Koha's CSRF token. The token endpoint and webhook URLs must use `https://`; nothing is sent to an `http://` URL. Changing the token endpoint host requires re-entering the client secret.
- The archive directory holds run logs and the ids of sent messages. Its files are `0600`; the default directory, and any the plugin creates, are `0700`. Files older than 30 days are deleted. Upgrading strips archives of earlier versions down to message ids.
- Messages are claimed before sending (`status` `deleted`, `failure_code` `WEBHOOK_CLAIMED <run id>`) so Koha does not send the raw YAML itself, and two runs never send the same message. If the token request fails, or the webhook answers with a server error, timeout, rate limit or rejected credentials (401, 403), they are held as `WEBHOOK_RETRY` and sent by the next run; if a run dies, its claimed messages are retried after an hour. Messages queued more than 5 days ago are given up as `WEBHOOK_EXPIRED` instead. Any other message that cannot be sent stays `deleted` with the reason in `failure_code` (`WEBHOOK_FAILED` for a webhook error). The plugin never sets `failed`, which can restrict the patron (`RestrictPatronsWithFailedNotices`).
- The inbound API routes require a logged in user with the `edit_notices` permission.

## Authentication Flow

The plugin uses OAuth2 client credentials flow:

1. Plugin requests an access token from the token endpoint using client credentials
2. Token is used in `Authorization: Bearer <token>` header for notice requests
3. Notices are POSTed to the webhook endpoint with optional `customer-id` header

## Payload Formats

### Full Format (default)

Sends the related patron, checkout, hold, item, bibliographic and library rows, limited to the fields a notice needs (see `%PAYLOAD_FIELDS` in the plugin). Patron rows carry identity and contact fields only: no date of birth, address, notes or login data.

### Minimal Format

Sends only identifiers, useful when the receiving service will fetch details itself:

```json
{
    "notice_type": "HOLD",
    "transport_type": "email",
    "message_id": 12345,
    "patron_id": 67890,
    "hold_id": 1053025
}
```

## Notice Templates

To send a message via webhook instead of having Koha process and send the notice locally, the message content must be a YAML blob of key/value pairs. The only required key is `webhook: yes`.

### Available Keys

| Key | Description |
|-----|-------------|
| `webhook` | Required. Must be `yes` to enable webhook processing |
| `patron` | borrowers.borrowernumber |
| `biblio` | biblio.biblionumber |
| `biblioitem` | biblioitems.biblioitemnumber |
| `item` | items.itemnumber |
| `library` | branches.branchcode |
| `checkout` | issues.issue_id (auto-imports patron, library, item, biblio, biblioitem) |
| `checkouts` | Comma-delimited list of issues.issue_id |
| `old_checkout` | old_issues.issue_id (for check-in notices) |
| `old_checkouts` | Comma-delimited list of old_issues.issue_id |
| `hold` | reserves.reserve_id |
| `holds` | Comma-delimited list of reserves.reserve_id |
| `old_hold` | old_reserves.reserve_id (for cancelled holds) |

### Notices that Koha builds incrementally vs. all at once

Two different shapes show up in Koha letter content, and the plugin handles both.

**Built incrementally (one event at a time):** `CHECKOUT`, `RENEWAL`, `CHECKIN`, `HOLDDGST`. Koha renders the template once per transaction and concatenates the rendered fragments into the message body, separating them with a line of **four or more dashes** (`----`). The body is usually **not** valid YAML as a single document. The plugin splits the body on `----`, loads each segment, and merges every `webhook: yes` segment into **one** webhook request. Two template shapes are supported:

- **Empty plural header + per-event id row.** Declare `holds:`, `checkouts:` or `old_checkouts:` (with no value) in the header, and emit a single id per event in the digest body (e.g. `[% hold.id %],`, `[% checkout.id %],` or `[% old_checkout.issue_id %],`). Bare numeric-id segments are attached to the list named by the header. **This is the preferred shape**, because it batches correctly when one Koha message covers several items. `old_hold` (HOLD_CANCELLATION) has no plural form and must use the mapping shape below.
- **Single-event mapping per render.** Write the template as a one-event mapping (e.g. `hold: [% hold.id %]`, `checkout: [% checkout.id %]`, or `old_checkout: [% old_checkout.issue_id %]`); each batched segment loads as its own valid YAML mapping and the plugin merges the singular ids across segments. Still supported, so existing templates keep working.

**Built all at once:** `PREDUEDGST`, `DUEDGST`, `AUTO_RENEWALS_DGST`. The full digest body is rendered in a single pass with the full collection in scope, so use a `FOREACH` loop in the template to emit one comma-separated list (e.g. `checkouts: [% FOREACH c IN checkouts %][% c.issue_id %],[% END %]`). The body is valid YAML; no `----` splitting is involved.

As a tolerance, the plugin also normalizes the invalid-YAML shape where a key like `holds:`, `checkouts:` or `old_checkouts:` is followed by bare numeric-id lines (one id per line, optional trailing comma) before the first `----` — those id lines are folded into the preceding key.

### Example Notice Templates

**CHECKOUT** (built incrementally: header declares `checkouts:` so id rows attach to checkouts; one id per `----` block):

```yaml
---
webhook: yes
library: [% branch.id %]
checkouts: 
----
[% checkout.id %],
----
---
```

If each batched event renders as a full YAML mapping with `checkout: [% checkout.id %]` (and `webhook: yes`), you do not need `checkouts:` in the header; the plugin merges every `checkout` id across segments.

**RENEWAL** (same shape as **CHECKOUT** — Koha appends one rendered fragment per renewal separated by `----`):

```yaml
---
webhook: yes
library: [% branch.id %]
checkouts: 
----
[% checkout.id %],
----
---
```

**CHECKIN** (built incrementally: header declares `old_checkouts:` so id rows attach to old checkouts; one id per `----` block):

```yaml
---
webhook: yes
library: [% branch.id %]
old_checkouts: 
----
[% old_checkout.issue_id %],
----
---
```

Note `old_checkout.issue_id` rather than `checkout.id` — a returned item has moved to `old_issues`, and the plugin resolves these ids via `Koha::Old::Checkouts`.

The older single-event mapping shape still works and needs no urgent migration, but it is no longer recommended:

```yaml
---
webhook: yes
old_checkout: [% old_checkout.issue_id %]
patron: [% borrower.borrowernumber %]
library: [% branch.id %]
---
```

**HOLD:**
```yaml
---
webhook: yes
hold: [% hold.id %]
---
```

**HOLDDGST** (digest: one hold id per `----` block; header must include `holds:` so id rows attach to holds):

```yaml
---
webhook: yes
holds: 
----
[% hold.id %],
----
---
```

If each digest row is a full YAML mapping with `hold: [% hold.id %]` (and `webhook: yes`), you do not need `holds:` in the header; the plugin merges every `hold` id across segments.

**HOLD_REMINDER:**
```yaml
---
webhook: yes
holds: [% FOREACH h IN holds %][% h.id %],[% END %]
---
```

**HOLD_CANCELLATION:**
```yaml
---
webhook: yes
old_hold: [% hold.id %]
library: [% branch.id %]
patron: [% borrower.id %]
---
```

**CANCEL_HOLD_ON_LOST:**
```yaml
---
webhook: yes
old_hold: [% hold.id %]
library: [% branch.id %]
patron: [% borrower.id %]
---
```

**PREDUE:** (requires Koha bug 29100)
```yaml
---
webhook: yes
patron: [% borrower.id %]
checkout: [% checkout.issue_id %]
---
```

**PREDUEDGST** (built all at once — use a `FOREACH` loop to emit a single comma-separated list):

```yaml
---
webhook: yes
patron: [% borrower.id %]
checkouts: [% FOREACH c IN checkouts %][% c.issue_id %],[% END %]
---
```

**DUE:**
```yaml
---
webhook: yes
checkout: [% checkout.issue_id %]
---
```

**DUEDGST** (built all at once — `FOREACH` loop, same shape as **PREDUEDGST**):

```yaml
---
webhook: yes
checkouts: [% FOREACH c IN checkouts %][% c.issue_id %],[% END %]
---
```

**AUTO_RENEWALS:**
```yaml
---
webhook: yes
checkout: [% checkout.id %]
---
```

**AUTO_RENEWALS_DGST** (built all at once — `FOREACH` loop, same shape as **PREDUEDGST** / **DUEDGST**):

```yaml
---
webhook: yes
checkouts: [% FOREACH c IN checkouts %][% c.issue_id %],[% END %]
---
```

**OVERDUE NOTICES:**
```yaml
---
webhook: yes
checkouts: [% FOREACH o IN overdues %][% o.id %],[% END %]
---
```

**MEMBERSHIP_EXPIRY:**
```yaml
---
webhook: yes
patron: [% borrower.borrowernumber %]
---
```

**WELCOME:**
```yaml
---
webhook: yes
patron: [% borrower.id %]
library: [% branch.id %]
---
```

## Inbound API (Optional)

For asynchronous webhook workflows, the plugin provides API endpoints that external services can call to update message status in Koha. They need an API user with the "Define notices" (`tools` / `edit_notices`) permission:

### Update Message Status
```
POST /api/v1/contrib/webhook_notifications/message/{message_id}/status
Query Parameters:
  - status (required): 'sent' or 'failed' ('failed' is stored as `deleted` with `failure_code` `WEBHOOK_DELIVERY_FAILED`)
  - subject (optional): Update message subject
  - content (optional): Update message content
```

### Update Message Content
```
POST /api/v1/contrib/webhook_notifications/message/{message_id}/content
Query Parameters:
  - content (required): New message content
  - subject (optional): New message subject
```

These endpoints are useful when your webhook service processes messages asynchronously and needs to report delivery status back to Koha.
