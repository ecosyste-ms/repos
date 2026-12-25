-- Stage 4 of 4: build the candidate, validate it, publish and clean up.
-- If publication stops between exchanges, keep the builder stopped and preserve scratch.
-- Check system.tables for the old serving UUID (build.serving) on the scratch candidate.
-- For a zero UUID, check for an empty placeholder instead. In the scratch database,
-- SELECT DISTINCT generation FROM rankings must return only the UUID of the serving
-- dependent_repositories table. Stop on any mismatch.
-- To finish, run only the usage_rankings exchange. Verify the serving generation
-- against dependent_repositories before continuing with the _previous tables and cleanup.
-- To roll back instead, reverse only the dependent_repositories exchange and verify
-- the old pair. On first publication this restores empty placeholders.
SET max_threads = 6, max_memory_usage = 80000000000,
    max_bytes_ratio_before_external_sort = 0, max_bytes_ratio_before_external_group_by = 0,
    max_bytes_before_external_sort = 8000000000, max_bytes_before_external_group_by = 40000000000,
    aggregation_memory_efficient_merge_threads = 1, temporary_files_buffer_size = 65536,
    join_algorithm = 'full_sorting_merge', optimize_move_to_prewhere_if_final = 0;

SELECT throwIf(count() != 1, 'Scratch tables do not match this build')
FROM {scratch:Identifier}.build
WHERE revision = {revision:String} AND serving_database = {serving:String}
  AND dependencies = (SELECT uuid FROM system.tables WHERE database = {scratch:String} AND name = 'dependencies')
  AND manifests = (SELECT uuid FROM system.tables WHERE database = {scratch:String} AND name = 'manifests')
  AND repositories = (SELECT uuid FROM system.tables WHERE database = {scratch:String} AND name = 'repositories')
  AND serving = (SELECT if(count() = 0, toUUID('00000000-0000-0000-0000-000000000000'), any(uuid)) FROM system.tables
                 WHERE database = {serving:String} AND name = 'dependent_repositories');

USE {scratch:Identifier};
DROP TABLE IF EXISTS edges;
DROP TABLE IF EXISTS catalog;
DROP TABLE IF EXISTS candidate;
DROP TABLE IF EXISTS rankings;

CREATE TABLE catalog
ENGINE = MergeTree ORDER BY id AS
SELECT id, assumeNotNull(host_id) AS host_id, dense_rank() OVER (ORDER BY full_name) AS name_rank,
       updated_at, created_at, stargazers_count, forks_count, open_issues_count,
       subscribers_count, size, pushed_at, language, tags_count, fork, archived
FROM repositories FINAL
WHERE _peerdb_is_deleted = 0 AND private = false AND ifNull(status, '') != 'Removed'
  AND host_id IS NOT NULL AND notEmpty(full_name);

CREATE TABLE candidate
ENGINE = MergeTree ORDER BY (ecosystem, package_name, id) AS
SELECT m.ecosystem, m.package_name, m.dependency_flags, m.declarations, r.*
FROM memberships AS m
INNER JOIN catalog AS r ON m.repository_id = r.id
LIMIT 0;

ALTER TABLE candidate MODIFY COLUMN declarations CODEC(ZSTD(3));
ALTER TABLE candidate ADD PROJECTION package_counts
    (SELECT ecosystem, package_name, count() GROUP BY ecosystem, package_name);

-- Larger blocks write about 30 times fewer parts for the serving table to merge.
INSERT INTO candidate
SELECT m.ecosystem, m.package_name, m.dependency_flags, m.declarations, r.*
FROM memberships AS m
INNER JOIN catalog AS r ON m.repository_id = r.id
SETTINGS min_insert_block_size_rows = 32000000, min_insert_block_size_bytes = 4000000000;

SELECT throwIf(count() = 0, 'Empty dependent repository rebuild') FROM candidate;

SELECT throwIf(sum(n) != (SELECT count() FROM candidate), 'Dependent repository counts disagree')
FROM (SELECT ecosystem, package_name, count() AS n FROM candidate GROUP BY ecosystem, package_name)
SETTINGS force_optimize_projection = 1;

CREATE TABLE rankings (
    generation UUID, ecosystem String, package_name String, dependents_count UInt64,
    popularity_rank UInt64, name_rank UInt64,
    PROJECTION by_name (SELECT generation, ecosystem, package_name, dependents_count, name_rank
                        ORDER BY ecosystem, name_rank),
    PROJECTION ecosystem_counts (SELECT generation, ecosystem, count() GROUP BY generation, ecosystem)
) ENGINE = MergeTree ORDER BY (ecosystem, popularity_rank);

-- Filter grouped names before assigning ranks. Direct dependency lookups keep all names.
CREATE TEMPORARY TABLE ranked_packages AS
SELECT ecosystem, package_name, n
FROM (SELECT ecosystem, package_name, count() AS n FROM candidate GROUP BY ecosystem, package_name)
WHERE NOT match(package_name, '[[:cntrl:]]')
  AND multiIf(
      ecosystem = 'npm', match(package_name, '^[a-zA-Z0-9~-][a-zA-Z0-9._~-]*$')
                      OR match(package_name, '^@[a-zA-Z0-9_~-][a-zA-Z0-9._~-]*/[a-zA-Z0-9_~-][a-zA-Z0-9._~-]*$'),
      ecosystem = 'pypi', match(package_name, '^[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?$'),
      ecosystem = 'rubygems', match(package_name, '^[a-zA-Z0-9._][a-zA-Z0-9._-]*$') AND match(package_name, '[a-zA-Z]'),
      ecosystem = 'alpm', match(package_name, '^[a-zA-Z0-9_+@][a-zA-Z0-9_+.@-]*$'),
      ecosystem = 'go', match(package_name, '^[a-zA-Z0-9][a-zA-Z0-9._~-]*(/[a-zA-Z0-9._~-]+)*$'),
      true)
SETTINGS force_optimize_projection = 1, optimize_aggregation_in_order = 1;

INSERT INTO rankings
SELECT (SELECT uuid FROM system.tables WHERE database = {scratch:String} AND name = 'candidate'),
       ecosystem, package_name, n,
       row_number() OVER (PARTITION BY ecosystem ORDER BY n DESC, package_name),
       row_number() OVER (PARTITION BY ecosystem ORDER BY lowerUTF8(package_name), package_name)
FROM ranked_packages;

SELECT throwIf(count() = 0 OR sum(dependents_count) != (SELECT sum(n) FROM ranked_packages), 'Usage rankings disagree')
FROM rankings;
DROP TEMPORARY TABLE ranked_packages;

CREATE TABLE IF NOT EXISTS {serving:Identifier}.dependent_repositories AS candidate;
CREATE TABLE IF NOT EXISTS {serving:Identifier}.usage_rankings AS rankings;
EXCHANGE TABLES {serving:Identifier}.dependent_repositories AND candidate;
EXCHANGE TABLES {serving:Identifier}.usage_rankings AND rankings;
DROP TABLE IF EXISTS {serving:Identifier}.dependent_repositories_previous;
RENAME TABLE candidate TO {serving:Identifier}.dependent_repositories_previous;
DROP TABLE IF EXISTS {serving:Identifier}.usage_rankings_previous;
RENAME TABLE rankings TO {serving:Identifier}.usage_rankings_previous;

DROP TABLE {scratch:Identifier}.memberships;
DROP TABLE {scratch:Identifier}.catalog;
DROP TABLE {scratch:Identifier}.dependencies;
DROP TABLE {scratch:Identifier}.manifests;
DROP TABLE {scratch:Identifier}.repositories;
DROP TABLE {scratch:Identifier}.build;
