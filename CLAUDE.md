# koha-plugin-webhook-notifications

Koha plugin that posts notices from the message queue to a webhook. Fork of ByWater's MessageBee with its own `1.0.x` version line.

## Layout
- `Koha/Plugin/Com/ByWaterSolutions/WebhookNotifications.pm`: the plugin. `{VERSION}` and `{MINIMUM_VERSION}` are filled in at release.
- `.../WebhookNotifications/API.pm` + `openapi.json`: inbound API routes.
- `t/`: tests. They need a Koha instance (koha-testing-docker). Locally: `ktd --name webhooks --single-plugin <this repo> up -d` with `SYNC_REPO` pointing at a Koha clone of the matching branch, then in the container `cd /kohadevbox/plugins/<repo> && PERL5LIB=/kohadevbox/koha:/kohadevbox/koha/lib:.:/kohadevbox/koha/t/lib prove -r t/`. `pluginsdir` in koha-conf.xml must include the repo, or `t/configure.t` and `t/api.t` fail with "bad template path" / install errors. Restart Plack (`koha-plack --restart kohadev`) after editing the module before testing in the browser.

## Releasing
Add CHANGELOG.md entries under `## [Unreleased]` as changes land. Before a release, open a PR that moves them under a `## [1.x.y] - DATE` heading (master only takes changes through a PR). After it merges, publish a GitHub release with a new `v1.x.y` tag and paste that version's entries into the release notes. CI runs the tests against Koha main, stable and oldstable, then builds the kpz (minimum Koha version pinned to 25.05.00 in the workflow) and attaches it with CHANGELOG.md to the release.
