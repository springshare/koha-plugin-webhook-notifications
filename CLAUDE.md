# koha-plugin-webhook-notifications

Koha plugin that posts notices from the message queue to a webhook. Fork of ByWater's MessageBee with its own `1.0.x` version line.

## Layout
- `Koha/Plugin/Com/ByWaterSolutions/WebhookNotifications.pm`: the plugin. `{VERSION}` and `{MINIMUM_VERSION}` are filled in at release.
- `.../WebhookNotifications/API.pm` + `openapi.json`: inbound API routes.
- `t/`: tests. They need a Koha instance (koha-testing-docker), so run them in CI.

## Releasing
Publish a GitHub release with a new `v1.0.x` tag. CI runs the tests against Koha main, stable and oldstable, then builds the kpz (minimum Koha version pinned to 25.05.00 in the workflow) and attaches it with CHANGELOG.md to the release. Update CHANGELOG.md before tagging.
