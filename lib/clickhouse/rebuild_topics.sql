-- Run with clickhouse-client --database repos --param_source=repos_peerdb --multiquery.
CREATE OR REPLACE TABLE topic_repositories_build
ENGINE = MergeTree ORDER BY (topic, host_id, id)
SETTINGS index_granularity = 1024 AS
SELECT arrayJoin(labels) AS topic, assumeNotNull(host_id) AS host_id, id, labels,
       full_name, stargazers_count, pushed_at, created_at, updated_at, last_synced_at, fork, archived,
       forks_count, open_issues_count, subscribers_count, size, language, tags_count
FROM (
    SELECT id, host_id, arrayDistinct(arrayFilter(t -> notEmpty(t), topics)) AS labels,
           full_name, stargazers_count, pushed_at, created_at, updated_at, last_synced_at, fork, archived,
           forks_count, open_issues_count, subscribers_count, size, language, tags_count
    FROM {source:Identifier}.repositories FINAL
    WHERE _peerdb_is_deleted = 0 AND host_id IS NOT NULL
      AND private = false AND ifNull(status, '') != 'Removed'
)
SETTINGS max_threads = 6, optimize_move_to_prewhere_if_final = 0;

SELECT throwIf(count() = 0, 'Empty topic rebuild') FROM topic_repositories_build;

-- Each overlapping part adds a granule to small topic lookups.
OPTIMIZE TABLE topic_repositories_build FINAL;
SELECT throwIf(count() != 1, 'Incomplete topic compaction')
FROM system.parts
WHERE database = currentDatabase() AND table = 'topic_repositories_build' AND active;

CREATE TABLE IF NOT EXISTS topic_repositories AS topic_repositories_build;
EXCHANGE TABLES topic_repositories AND topic_repositories_build;
DROP TABLE IF EXISTS topic_repositories_previous;
RENAME TABLE topic_repositories_build TO topic_repositories_previous;
