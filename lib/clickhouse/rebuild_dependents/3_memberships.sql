-- Stage 3 of 4: group the ordered rows without holding the groups in memory.
SET max_threads = 6, max_memory_usage = 80000000000, optimize_aggregation_in_order = 1,
    min_insert_block_size_rows = 32000000, min_insert_block_size_bytes = 4000000000,
    max_bytes_ratio_before_external_group_by = 0, max_bytes_before_external_group_by = 20000000000;

SELECT throwIf(count() != 1, 'Scratch tables do not match this build')
FROM {scratch:Identifier}.build
WHERE revision = {revision:String} AND serving_database = {serving:String}
  AND dependencies = (SELECT uuid FROM system.tables WHERE database = {scratch:String} AND name = 'dependencies')
  AND manifests = (SELECT uuid FROM system.tables WHERE database = {scratch:String} AND name = 'manifests')
  AND repositories = (SELECT uuid FROM system.tables WHERE database = {scratch:String} AND name = 'repositories')
  AND serving = (SELECT if(count() = 0, toUUID('00000000-0000-0000-0000-000000000000'), any(uuid)) FROM system.tables
                 WHERE database = {serving:String} AND name = 'dependent_repositories');

USE {scratch:Identifier};
DROP TABLE IF EXISTS memberships_building;

CREATE TABLE memberships_building
ENGINE = MergeTree ORDER BY (repository_id, ecosystem, package_name)
SETTINGS max_bytes_to_merge_at_max_space_in_pool = 8589934592 AS
-- Restore the dictionary encoding that groupArray removes from the kinds.
SELECT repository_id, ecosystem, package_name, groupBitOr(flag) AS dependency_flags,
       CAST(groupArray(declaration),
            'Array(Tuple(requirements Nullable(String), manifest_kind LowCardinality(Nullable(String)), kind LowCardinality(Nullable(String))))') AS declarations
FROM edges
GROUP BY repository_id, ecosystem, package_name;

RENAME TABLE memberships_building TO memberships;
DROP TABLE edges;
