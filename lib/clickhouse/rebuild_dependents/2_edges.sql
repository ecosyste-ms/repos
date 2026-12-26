-- Stage 2 of 4: one scan of dependencies, joined to manifests in memory and
-- written ungrouped in membership order.
SET max_threads = 6, max_memory_usage = 80000000000, join_algorithm = 'hash',
    min_insert_block_size_rows = 32000000, min_insert_block_size_bytes = 4000000000,
    optimize_move_to_prewhere_if_final = 0;

SELECT throwIf(count() != 1, 'Scratch tables do not match this build')
FROM {scratch:Identifier}.build
WHERE revision = {revision:String} AND serving_database = {serving:String}
  AND dependencies = (SELECT uuid FROM system.tables WHERE database = {scratch:String} AND name = 'dependencies')
  AND manifests = (SELECT uuid FROM system.tables WHERE database = {scratch:String} AND name = 'manifests')
  AND repositories = (SELECT uuid FROM system.tables WHERE database = {scratch:String} AND name = 'repositories')
  AND serving = (SELECT if(count() = 0, toUUID('00000000-0000-0000-0000-000000000000'), any(uuid)) FROM system.tables
                 WHERE database = {serving:String} AND name = 'dependent_repositories');

USE {scratch:Identifier};
DROP TABLE IF EXISTS edges_building;

-- Each file type gets four bits (other, development, runtime, missing).
-- Pair the two kinds before grouping so filters cannot match unrelated declarations.
-- The table is read once and dropped, so merges into parts above 8 GiB are wasted writes.
CREATE TABLE edges_building
ENGINE = MergeTree ORDER BY (repository_id, ecosystem, package_name)
SETTINGS max_bytes_to_merge_at_max_space_in_pool = 8589934592 AS
SELECT m.repository_id, lowerUTF8(d.ecosystem) AS ecosystem, d.package_name,
       bitShiftLeft(toUInt16(1), m.file_offset + d.kind_offset) AS flag,
       CAST((d.requirements, m.manifest_kind, d.dep_kind),
            'Tuple(requirements Nullable(String), manifest_kind LowCardinality(Nullable(String)), kind LowCardinality(Nullable(String)))') AS declaration
FROM (
    SELECT assumeNotNull(manifest_id) AS manifest_key, assumeNotNull(ecosystem) AS ecosystem,
           assumeNotNull(package_name) AS package_name,
           requirements, toLowCardinality(kind) AS dep_kind,
           multiIf(kind = 'development', 1, kind = 'runtime', 2, empty(ifNull(kind, '')), 3, 0) AS kind_offset
    FROM dependencies FINAL
    WHERE _peerdb_is_deleted = 0 AND manifest_id IS NOT NULL
      AND notEmpty(ecosystem) AND notEmpty(package_name)
) AS d
INNER JOIN (
    SELECT id, assumeNotNull(repository_id) AS repository_id,
           toLowCardinality(kind) AS manifest_kind,
           multiIf(kind = 'manifest', 0, kind = 'lockfile', 4, 8) AS file_offset
    FROM manifests FINAL
    WHERE _peerdb_is_deleted = 0 AND tag_id IS NULL AND repository_id IS NOT NULL
      AND position(concat('/', ifNull(filepath, '')), '/node_modules/') = 0
      AND position(concat('/', ifNull(filepath, '')), '/bower_components/') = 0
) AS m ON d.manifest_key = m.id;

RENAME TABLE edges_building TO edges;
