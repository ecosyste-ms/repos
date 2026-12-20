-- Run with clickhouse-client --database repos_peerdb --param_scratch=repos_scratch --param_serving=repos --multiquery.
-- Use a dedicated empty scratch database outside the app's grants.
SET max_threads = 6, max_memory_usage = 32000000000,
    max_bytes_ratio_before_external_sort = 0,
    max_bytes_ratio_before_external_group_by = 0,
    max_bytes_before_external_sort = 2000000000,
    max_bytes_before_external_group_by = 2000000000,
    join_algorithm = 'full_sorting_merge', optimize_move_to_prewhere_if_final = 0;

SELECT throwIf(currentDatabase() IN ({scratch:String}, {serving:String}) OR {scratch:String} = {serving:String},
               'Mirror, scratch and serving databases must be separate');
SELECT throwIf(count() > 0, 'Scratch database must be empty') FROM system.tables WHERE database = {scratch:String};

CREATE TABLE {scratch:Identifier}.dependencies CLONE AS dependencies;
CREATE TABLE {scratch:Identifier}.manifests CLONE AS manifests;
CREATE TABLE {scratch:Identifier}.repositories CLONE AS repositories;

USE {scratch:Identifier};

CREATE TABLE memberships
ENGINE = MergeTree ORDER BY (repository_id, ecosystem, package_name) AS
-- Each file type gets four bits (other, development, runtime, missing).
-- Pair the two kinds before grouping so filters cannot match unrelated declarations.
SELECT m.repository_id, lowerUTF8(d.ecosystem) AS ecosystem, d.package_name,
       groupBitOr(bitShiftLeft(toUInt16(1), m.file_offset + d.kind_offset)) AS dependency_flags
FROM (
    SELECT assumeNotNull(manifest_id) AS manifest_key, assumeNotNull(ecosystem) AS ecosystem,
           assumeNotNull(package_name) AS package_name,
           multiIf(kind = 'development', 1, kind = 'runtime', 2, empty(ifNull(kind, '')), 3, 0) AS kind_offset
    FROM dependencies FINAL
    WHERE _peerdb_is_deleted = 0 AND manifest_id IS NOT NULL
      AND notEmpty(ecosystem) AND notEmpty(package_name)
) AS d
INNER JOIN (
    SELECT id, assumeNotNull(repository_id) AS repository_id,
           multiIf(kind = 'manifest', 0, kind = 'lockfile', 4, 8) AS file_offset
    FROM manifests FINAL
    WHERE _peerdb_is_deleted = 0 AND tag_id IS NULL AND repository_id IS NOT NULL
) AS m ON d.manifest_key = m.id
GROUP BY m.repository_id, lowerUTF8(d.ecosystem), d.package_name;

CREATE TABLE catalog
ENGINE = MergeTree ORDER BY id AS
SELECT id, assumeNotNull(host_id) AS host_id, dense_rank() OVER (ORDER BY full_name) AS name_rank,
       updated_at, created_at, last_synced_at, stargazers_count, forks_count, open_issues_count,
       subscribers_count, size, pushed_at, language, tags_count, fork, archived
FROM repositories FINAL
WHERE _peerdb_is_deleted = 0 AND private = false AND ifNull(status, '') != 'Removed'
  AND host_id IS NOT NULL AND notEmpty(full_name);

CREATE TABLE candidate
ENGINE = MergeTree ORDER BY (ecosystem, package_name, id) AS
SELECT m.ecosystem, m.package_name, m.dependency_flags, r.*
FROM memberships AS m
INNER JOIN catalog AS r ON m.repository_id = r.id
LIMIT 0;

ALTER TABLE candidate ADD PROJECTION package_counts
    (SELECT ecosystem, package_name, count() GROUP BY ecosystem, package_name);

INSERT INTO candidate
SELECT m.ecosystem, m.package_name, m.dependency_flags, r.*
FROM memberships AS m
INNER JOIN catalog AS r ON m.repository_id = r.id;

SELECT throwIf(count() = 0, 'Empty dependent repository rebuild') FROM candidate;

SELECT throwIf(sum(n) != (SELECT count() FROM candidate), 'Dependent repository counts disagree')
FROM (SELECT ecosystem, package_name, count() AS n FROM candidate GROUP BY ecosystem, package_name)
SETTINGS force_optimize_projection = 1;

CREATE TABLE IF NOT EXISTS {serving:Identifier}.dependent_repositories AS candidate;
EXCHANGE TABLES {serving:Identifier}.dependent_repositories AND candidate;
DROP TABLE IF EXISTS {serving:Identifier}.dependent_repositories_previous;
RENAME TABLE candidate TO {serving:Identifier}.dependent_repositories_previous;

DROP TABLE {scratch:Identifier}.memberships;
DROP TABLE {scratch:Identifier}.catalog;
DROP TABLE {scratch:Identifier}.dependencies;
DROP TABLE {scratch:Identifier}.manifests;
DROP TABLE {scratch:Identifier}.repositories;
