-- clickhouse-client --readonly=1 --max_threads=4 --optimize_move_to_prewhere_if_final=0 \
--   --param_source=repos_peerdb --param_min_host=500 < lib/clickhouse/host_popularity.sql
-- Use the dependents catalog's visibility rules and only positive star counts.
-- Only hosts below min_host contribute to the shared pool for their forge kind.
-- top_percent counts the percentage strictly above a bucket. Use top_percent < 1
-- to include the entire tie at the cutoff. A missing bucket has no percentile.
WITH buckets AS (
    SELECT assumeNotNull(r.host_id) AS host_id, lowerUTF8(assumeNotNull(h.kind)) AS kind,
           assumeNotNull(r.stargazers_count) AS stars, count() AS repositories
    FROM {source:Identifier}.repositories AS r FINAL
    INNER JOIN {source:Identifier}.hosts AS h FINAL ON r.host_id = h.id
    WHERE r._peerdb_is_deleted = 0 AND h._peerdb_is_deleted = 0
      AND r.private = false AND ifNull(r.status, '') != 'Removed' AND notEmpty(r.full_name)
      AND r.stargazers_count > 0 AND notEmpty(h.kind)
    GROUP BY host_id, kind, stars
), host_ranks AS (
    SELECT *,
           sum(repositories) OVER (PARTITION BY host_id) AS host_total,
           sum(repositories) OVER (PARTITION BY host_id ORDER BY stars DESC) - repositories AS host_above,
           toBool(host_total < {min_host:UInt64}) AS use_kind
    FROM buckets
), ranks AS (
    SELECT *,
           sumIf(repositories, use_kind) OVER (PARTITION BY kind) AS kind_total,
           -- RANGE includes the entire tie across hosts, so subtract all of it.
           sumIf(repositories, use_kind) OVER (PARTITION BY kind ORDER BY stars DESC RANGE UNBOUNDED PRECEDING)
               - sumIf(repositories, use_kind) OVER (PARTITION BY kind, stars) AS kind_above
    FROM host_ranks
)
SELECT host_id, kind, stars, repositories, host_total, host_above, kind_total, kind_above, use_kind,
       if(use_kind, kind_above, host_above) * 100.0 / if(use_kind, kind_total, host_total) AS top_percent
FROM ranks
