# How repositories stay up to date

repos.ecosyste.ms tracks repositories across GitHub, GitLab, Gitea, Bitbucket, and other hosts. Keeping them current involves crawling for new repositories, polling for recent changes, importing events from GHArchive, accepting pings from sibling services, and running periodic sweeps for anything that fell behind.

This is all best effort. repos.ecosyste.ms is a free, open source service and there are no guarantees about how fresh any given repository's data will be. The system prioritises recently active repositories and eventually catches up on the rest, but delays happen.

All scheduling is defined in [`app.json`](../app.json) as Heroku-style cron entries. All cron tasks use [`CronLock`](../lib/cron_lock.rb) (a Redis NX SET with TTL) to prevent overlapping executions. Sidekiq processes background jobs across several queues (critical, default, ping, extra, dependencies, tags).

## Discovering new repositories

Every 5 minutes, the [`repositories:crawl`](../lib/tasks/repositories.rake#L51) task calls [`Host#crawl_repositories_async`](../app/models/host.rb#L196) for each host. Each host type paginates through its API differently:

- **GitHub** queries timeline.ecosyste.ms's `/api/v1/events/repository_names`, which reflects the GitHub public events firehose. It paginates backward through event IDs to find recently active repository names.
- **GitLab** paginates through `/api/v4/projects?per_page=100&order_by=id`, storing the last page position in Redis for resumption.
- **Gitea** paginates through `/api/v1/repos/search?sort=id`, also storing progress in Redis.
- **Bitbucket** follows `next` link-based pagination from `/2.0/repositories?pagelen=100`, storing the continuation URL in Redis.

Any repository found during crawling that isn't already tracked gets created via [`Host#sync_repository`](../app/models/host.rb#L82).

## Polling for recently changed repositories

Every 15 minutes, [`repositories:sync_recently_active`](../lib/tasks/repositories.rake) polls hosts in random order. The time between checks on a given host can exceed 15 minutes, so the GitLab, Gitea and Forgejo polls overlap.

- [GitHub](../app/models/hosts/github.rb) uses the last 15 minutes of public events from timeline.ecosyste.ms.
- [GitLab](../app/models/hosts/gitlab.rb) checks the last 90 minutes of project activity. [GitLab updates `last_activity_at` at most once an hour](https://docs.gitlab.com/api/projects/), so the window includes an extra hour.
- [Gitea and Forgejo](../app/models/hosts/gitea.rb) check the last 30 minutes of updates using `updated_at`.

GitLab, Gitea and Forgejo return the most recent projects first. Repos checks each timestamp on the final page and includes projects updated during the cutoff second. [Each poll](../app/models/host.rb) queues up to 1,000 repository names per host.

## GHArchive import

Every hour, [`gharchive:import_recent`](../app/models/host.rb) runs the [`GharchiveImporter`](../app/services/gharchive_importer.rb) which downloads and processes the GHArchive hourly data dump (with a 2-hour delay to allow for data availability).

The importer:

1. Downloads the gzipped JSONL file from `data.gharchive.org/{date}-{hour}.json.gz`
2. Filters for `PushEvent` and `ReleaseEvent` entries only
3. Groups events by repository name
4. For repos with a `ReleaseEvent`: if the repo is already tracked, queues a [`DownloadTagsWorker`](../app/sidekiq/download_tags_worker.rb) to fetch new tags. If not tracked, queues a [`PingWorker`](../app/sidekiq/ping_worker.rb) to create it.
5. For all repos with any event: queues a `PingWorker` to trigger a sync

Jobs are enqueued in batches of 1000. The [`Import`](../app/models/import.rb) model tracks which hours have been imported to avoid reprocessing.

## Tags and releases

When files change, [`sync_extra_details`](../app/models/repository.rb) checks tags if the repository has never had a check or the last one was at least a month ago. A forced sync always checks tags.

The importance sweep checks tags independently of metadata freshness. Critical repositories become eligible after a day and other interesting repositories after a week. GitHub checks share the first request across up to ten repositories. Other supported forges use individual requests.

- A `ReleaseEvent` from GH Archive or OpenDigger queues a [`DownloadTagsWorker`](../app/sidekiq/download_tags_worker.rb) on `tags` for a tracked repository, even after a recent check.
- **Via timeline.** Every 20 minutes, [`repositories:download_tags`](../lib/tasks/repositories.rake#L36) calls [`Hosts::Github#sync_repos_with_tags`](../app/models/hosts/github.rb#L425), which queries timeline.ecosyste.ms for recent `ReleaseEvent` entries and downloads tags for the affected repos.
- **Bulk catch-up.** [`Repository.download_tags_async`](../app/models/repository.rb#L120) queues up to 5000 non-fork repos ordered by `tags_last_synced_at` ascending, skipping if the tags queue already has over 5000 jobs.

For GitHub, tags are fetched via GraphQL ([`fetch_tags_graphql`](../app/models/hosts/github.rb#L259)) with pagination, 100 per page, ordered by commit date descending. Only new tags (not already in the database) are inserted.

## Inbound pings

Sibling ecosyste.ms services and external callers can trigger syncs via ping endpoints:

**Repository ping** -- [`GET /api/v1/hosts/:host_id/repositories/:id/ping`](../app/controllers/api/v1/repositories_controller.rb#L117)

Queues a [`PingWorker`](../app/sidekiq/ping_worker.rb#L1) which checks if the repo was synced in the last week. If so, it schedules a deferred re-sync 1 day later. Otherwise it syncs immediately and also queues [`sync_extra_details_async`](../app/models/repository.rb#L272) if the repo is a non-fork with changed files.

**Owner ping** -- [`GET /api/v1/hosts/:host_id/owners/:id/ping`](../app/controllers/api/v1/owners_controller.rb#L61)

Queues a `PingOwnerWorker` which syncs the owner record and their repositories.

**Package usage ping** -- [`GET /api/v1/usage/:ecosystem/:name/ping`](../app/controllers/api/v1/usage_controller.rb#L42)

Syncs package usage metadata from packages.ecosyste.ms for the given ecosystem/package combination.

## Outbound pings

When a sync changes a repository or its metadata files, [`ping_packages_async`](../app/models/repository.rb) adds the repository ID to a Redis set after commit. Repeated updates to the same repository share one entry.

Every minute, [`packages:flush_pings`](../lib/tasks/packages.rake) sends up to 30 batches of 100 repository IDs and current URLs to `POST /api/v1/packages/bulk_ping` on Packages. [`PackagePings`](../app/services/package_pings.rb) keeps new updates separate during delivery and removes each batch once Packages acknowledges it. If delivery fails, the next run retries outstanding IDs before sending new ones.

## Extra details

When a repository's files have changed (the `files_changed` flag is set because `pushed_at` moved), [`sync_extra_details`](../app/models/repository.rb#L276) runs the following:

1. **Parse dependencies** via [`parse_dependencies`](../app/models/repository.rb#L174) -- submits the repo's archive to parser.ecosyste.ms, which returns manifest files and their dependencies. If the parser job is still running, retries in 10 minutes. On completion, records manifests and dependencies, then updates [`RepositoryUsage`](../app/models/repository_usage.rb) records.
2. **Update metadata files** via [`update_metadata_files`](../app/models/repository.rb#L377) -- fetches the file list from archives.ecosyste.ms and looks for README, CHANGELOG, LICENSE, FUNDING, SECURITY, CITATION, and other standard files. Parses FUNDING.yaml/json for funding links.
3. Check tags and releases if due or forced.
4. **Sync scorecard** via `sync_scorecard_async` -- fetches the OpenSSF Scorecard from api.scorecard.dev.

The [`repositories:sync_extra_details`](../lib/tasks/repositories.rake#L22) cron task runs every 5 minutes (though the task body is currently commented out -- extra details are triggered reactively when `files_changed` is set during sync).

Dependency parsing has its own cron entry: [`repositories:parse_missing_dependencies`](../lib/tasks/repositories.rake#L29) runs every 15 minutes to retry pending parser jobs and queue non-fork repos that haven't been parsed yet, up to 2000 at a time, skipping if the dependencies queue exceeds 2000 jobs.

## Catch-up sweeps

Every 10 minutes, [`repositories:sync_inactive`](../lib/tasks/repositories.rake#L4) reads the next 3000 repository IDs from a primary-key cursor stored in Redis, skipping the run if the default queue already has 10,000+ jobs. The sweep captures the highest repository ID at the start of each pass so newly inserted rows do not keep moving its endpoint.

[`SyncInactiveRepositoryWorker`](../app/sidekiq/sync_inactive_repository_worker.rb) skips forks, archived repositories, and repositories synced within the last week. This keeps the database query bounded without maintaining an index on `last_synced_at`.

## Sync throttling

- [`Repository#sync`](../app/models/repository.rb#L189) skips if synced in the last week (unless forced), scheduling a deferred re-sync 1 day after the last sync.
- [`PingWorker`](../app/sidekiq/ping_worker.rb#L10) applies the same 1-week freshness check.
- [`Repository.parse_dependencies_async`](../app/models/repository.rb#L110) checks the dependencies queue size and bails at 2000.
- [`Repository.download_tags_async`](../app/models/repository.rb#L120) checks the tags queue size and bails at 5000.
- Most workers use `sidekiq_options lock: :until_executed, lock_expiration: 1.day.to_i` to prevent duplicate jobs.

## Owner syncing

Every 10 minutes, [`hosts:sync_owners`](../lib/tasks/hosts.rake#L12) syncs the 2500 owners with the oldest `last_synced_at`.

[`Host#sync_owner`](../app/models/host.rb#L308) skips owners synced in the last week. Otherwise it:

1. Updates local counts (repositories_count, total_stars)
2. Fetches the owner record from the host API (via GraphQL for GitHub)
3. Creates or updates the Owner record with login, name, kind (user/org), avatar, bio, location, etc.
4. Calls `owner.sync_repositories` to sync their repos

## What happens during a repository sync

When [`Host#sync_repository`](../app/models/host.rb#L82) runs:

**For an existing repo:**
1. Call [`Repository#sync`](../app/models/repository.rb#L189), which checks freshness (1 week) and then calls `update_from_host`.

**For a new repo:**
1. Fetch repository data from the host API.
2. Validate essential fields (full_name, created_at, uuid).
3. Handle renames by tracking `previous_names`.
4. Set `files_changed = true` if `pushed_at` changed.
5. Save the record.
6. If anything changed: [`ping_packages_async`](../app/models/repository.rb#L472) to notify packages.ecosyste.ms.
7. If non-fork and files changed: [`sync_extra_details_async`](../app/models/repository.rb#L272) to parse dependencies, fetch metadata files, download tags, and fetch scorecard.
8. [`sync_owner`](../app/models/host.rb#L308) to ensure the owner record exists and is current.

## Housekeeping

| Schedule | Task |
|---|---|
| Daily midnight | [`hosts:check_github_tokens`](../lib/tasks/hosts.rake#L4) -- validates all stored GitHub API tokens |
| Daily 2am | [`hosts:check_status`](../lib/tasks/hosts.rake#L19) -- checks HTTP status and response time for each host |
| Daily 4am | [`repositories:fetch_dependencies_for_github_actions_tags`](../lib/tasks/repositories.rake#L67) -- special dependency parsing for GitHub Actions tags |
| Daily 6am | `sitemap:refresh_with_lock` -- regenerates the sitemap |
| Weekly (Sunday midnight) | [`repositories:clean_up_sidekiq_unique_jobs`](../lib/tasks/repositories.rake#L74) -- clears the unique jobs digest set |

## Reporting problems

If a repository is out of date or missing, open an issue at https://github.com/ecosyste-ms/repos/issues with:

- The host and repository full name (or URL on repos.ecosyste.ms)
- What you expected to see vs what's showing
- When the repository was last pushed to or had a release, if you know
- Whether the repository was recently renamed, transferred, or made private
