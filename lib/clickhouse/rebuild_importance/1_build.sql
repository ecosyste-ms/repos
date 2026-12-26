-- Run one builder at a time with clickhouse-client --multiquery --database repos_importance
-- --param_source=repos_peerdb --param_packages=peerdb --param_repos=repos --param_min_host=500
-- After an interrupted publication the publishing table may hold the old generation.
-- Check its UUID against the publication request before retrying (see 2_publish.sql).
SELECT throwIf(count() > 0, 'Existing importance build requires inspection')
FROM system.tables WHERE database = currentDatabase()
  AND name IN ('repository_importance_build', 'repository_importance_publishing');

SET optimize_move_to_prewhere_if_final = 0, max_threads = 4, join_use_nulls = 0;

CREATE TEMPORARY TABLE registries ENGINE = Memory AS
WITH lowerUTF8(ifNull(ecosystem, '')) AS family,
     JSONExtractRaw(ifNull(metadata, ''), 'lifecycle') AS life,
     toDateOrNull(JSONExtractString(life, 'release_date')) AS released,
     toDateOrNull(JSONExtractString(life, 'support_end')) AS support_end,
     toDate(now('UTC')) AS observation
SELECT id, family, if(family IN ('debian', 'ubuntu'), 'deb', family) AS lineage,
       family IN ('conda','adelie','fdroid','flathub','gentoo','guix','homebrew','ips','spack','vcpkg')
       OR (family = 'arch' AND JSONExtractString(ifNull(metadata, ''), 'kind') = 'official')
       OR (family IN ('alpine','deb','debian','freebsd','nixpkgs','openbsd','pkgsrc','postmarketos','rpm','ubuntu')
           AND (JSONExtractBool(life, 'rolling') OR
                ((released IS NULL OR released <= observation) AND empty(JSONExtractString(life, 'missing_since'))
                 AND support_end > observation))) AS distribution,
       observation
FROM {packages:Identifier}.registries FINAL WHERE _peerdb_is_deleted = 0;

CREATE TEMPORARY TABLE active_packages ENGINE = MergeTree ORDER BY rid AS
-- Zero can be the best percentile or a placeholder for an unmeasured signal.
WITH JSONExtract(ifNull(rankings, ''), 'Tuple(downloads Nullable(Float64), dependent_repos_count Nullable(Float64), dependent_packages_count Nullable(Float64), docker_downloads_count Nullable(Float64))') AS ranks,
     [ranks.1, ranks.2, ranks.3, ranks.4] AS percentiles,
     [downloads, dependent_repos_count, dependent_packages_count, docker_downloads_count] AS amounts,
     arrayFilter((r, n) -> isNotNull(r) AND (r != 0 OR n > 0), percentiles, amounts) AS usable,
     arrayCount((r, n) -> isNotNull(r) AND n > 0, percentiles, amounts) >= 2 AS supported
SELECT ifNull(repository_id, 0) AS rid, ifNull(clickhouse_upstream_repository_id, 0) AS upstream,
       ifNull(registry_id, 0) AS registry, ifNull(name, '') AS module,
       greatest(ifNull(dependent_repos_count, 0), 0) AS dr, ifNull(docker_downloads_count, 0) AS images,
       toUInt8(ifNull(critical, false)) AS flagged,
       if(supported, arrayAvg(arrayMap(x -> assumeNotNull(x), usable)), 100.) AS pct
FROM {packages:Identifier}.packages FINAL
WHERE _peerdb_is_deleted = 0 AND status = 'active' AND (rid > 0 OR upstream > 0);

CREATE TEMPORARY TABLE distribution_links ENGINE = MergeTree ORDER BY repository AS
SELECT if(lineage = 'deb', upstream, rid) AS repository, family, lineage, module
FROM active_packages INNER JOIN registries ON registry = id
WHERE distribution AND repository > 0;

CREATE TEMPORARY TABLE hosts ENGINE = Memory AS
SELECT id, lowerUTF8(ifNull(name, '')) AS host, lowerUTF8(ifNull(kind, '')) AS forge
FROM {source:Identifier}.hosts FINAL WHERE _peerdb_is_deleted = 0;

-- Keep the full denominator for global ranks, including repositories without any signal.
CREATE TEMPORARY TABLE public_repos ENGINE = MergeTree ORDER BY rid AS
SELECT id AS rid, assumeNotNull(host_id) AS host_id, ifNull(stargazers_count, -1) AS stars,
       ifNull(forks_count, -1) AS forks,
       lowerUTF8(arrayElement(splitByChar('/', assumeNotNull(full_name)), 1)) AS owner,
       if(id IN (SELECT repository FROM distribution_links), lowerUTF8(assumeNotNull(full_name)), '') AS path
FROM {source:Identifier}.repositories FINAL
WHERE _peerdb_is_deleted = 0 AND private = false AND ifNull(status, '') != 'Removed'
  AND host_id IS NOT NULL AND notEmpty(full_name);

CREATE TEMPORARY TABLE distributions ENGINE = MergeTree ORDER BY rid AS
SELECT rid, toUInt16(uniqExact(lineage)) AS families
FROM public_repos INNER JOIN distribution_links ON rid = repository INNER JOIN hosts ON host_id = id
WHERE host != 'salsa.debian.org'
  AND (host, path) NOT IN (('github','nixos/nixpkgs'), ('github','openindiana/oi-userland'),
                            ('gitlab.com','postmarketos/pmaports'), ('gitlab.alpinelinux.org','alpine/aports'))
  AND NOT (family = 'conda' AND (endsWith(path, '-feedstock') OR startsWith(path, 'anacondarecipes/')))
  AND NOT (family = 'homebrew' AND path IN ('homebrew/homebrew-cask','homebrew/homebrew-core'))
  AND NOT (family = 'vcpkg' AND host = 'github' AND path = 'microsoft/vcpkg')
  AND NOT (family = 'spack' AND host = 'github' AND path IN ('spack/spack','spack/spack-packages'))
  AND NOT (family = 'fdroid' AND host = 'gitlab.com' AND path = 'f-droid/fdroiddata')
  AND NOT (family = 'flathub' AND host = 'github' AND path = concat('flathub/', lowerUTF8(module)))
  AND NOT (family = 'arch' AND host = 'gitlab.archlinux.org' AND startsWith(path, 'archlinux/packaging/packages/'))
GROUP BY rid;

CREATE TEMPORARY TABLE attention ENGINE = Memory AS
WITH buckets AS (
    SELECT host_id, stars, count() AS n FROM public_repos WHERE stars > 0 GROUP BY host_id, stars
), grouped AS (
    SELECT *, if(sum(n) OVER (PARTITION BY host_id) >= {min_host:UInt64}, toString(host_id), forge) AS pool
    FROM buckets INNER JOIN hosts ON host_id = id WHERE notEmpty(forge)
), sizes AS (
    SELECT pool, stars, sum(n) AS size FROM grouped GROUP BY pool, stars
), cuts AS (
    SELECT pool, stars, (sum(size) OVER (PARTITION BY pool ORDER BY stars DESC) - size) * 100.
           / sum(size) OVER (PARTITION BY pool) AS percentile FROM sizes
)
SELECT host_id, stars, n, percentile FROM grouped INNER JOIN cuts USING (pool, stars);

SELECT throwIf(countIf(stars > 0) != (SELECT sum(n) FROM attention), 'Missing starred host')
FROM public_repos;

CREATE TEMPORARY TABLE adoption ENGINE = MergeTree ORDER BY rid AS
SELECT rid, max(dr) AS dependents, max(flagged) AS package_flag,
       minOrNullIf(pct, pct >= 0 AND pct < 10) AS usage_percent
FROM active_packages WHERE rid > 0 AND (dr > 0 OR flagged OR (pct >= 0 AND pct < 10))
GROUP BY rid;

CREATE TEMPORARY TABLE metrics ENGINE = MergeTree ORDER BY rid AS
SELECT rid, stars, forks, dependents, package_flag, usage_percent, families,
       if(stars > 0, percentile, NULL) AS star_percent,
       (toUInt64(greatest(stars, 0)) + 1) * (toUInt64(dependents) + 1) AS score,
       toUInt8(ifNull(star_percent < 1, false)) AS high_attention,
       toUInt8(ifNull(usage_percent < 1, false)) AS usage_leader
FROM public_repos LEFT JOIN adoption USING (rid) LEFT JOIN distributions USING (rid)
LEFT JOIN attention USING (host_id, stars)
WHERE score > 1 OR families > 0 OR package_flag OR usage_percent IS NOT NULL;

CREATE TEMPORARY TABLE score_ranks ENGINE = Memory AS
SELECT score, sum(n) OVER (ORDER BY score DESC) - n + 1 AS score_rank
FROM (SELECT score, count() AS n FROM metrics GROUP BY score);

-- Unscored repositories are absent from metrics, so a cutoff at one would omit ties.
SELECT throwIf(countIf(score > 1) * 100 < (SELECT count() FROM public_repos), 'Insufficient scored repositories')
FROM metrics;

-- Go usage alone can come entirely from sibling repositories.
CREATE TEMPORARY TABLE go_modules ENGINE = MergeTree ORDER BY module AS
WITH go AS (SELECT id FROM registries WHERE family = 'go')
SELECT rid, module, dr, pct >= 0 AND pct < 1 AS leader
FROM active_packages WHERE registry IN go AND rid IN (
    SELECT rid FROM active_packages
    WHERE rid IN (SELECT rid FROM metrics WHERE usage_leader AND NOT package_flag AND NOT high_attention AND families = 0)
    GROUP BY rid HAVING countIf(registry IN go AND images > 0) = 0
       AND countIf(registry NOT IN go AND (dr > 0 OR (pct >= 0 AND pct < 1))) = 0
);

CREATE TEMPORARY TABLE consumers ENGINE = MergeTree ORDER BY module AS
SELECT package_name AS module, id AS consumer, ifNull(fork = false AND archived = false, false) AS eligible
FROM {repos:Identifier}.dependent_repositories
WHERE ecosystem = 'go' AND package_name IN (SELECT module FROM go_modules);

SELECT throwIf(count() = 0 AND (SELECT countIf(dr > 0) FROM go_modules) > 0,
               'Missing Go dependency coverage') FROM consumers;

CREATE TEMPORARY TABLE owners ENGINE = Memory AS
SELECT rid AS owner_id, host_id, owner FROM public_repos
WHERE rid IN (SELECT rid FROM go_modules) OR rid IN (SELECT consumer FROM consumers WHERE eligible);

CREATE TEMPORARY TABLE internal_projects ENGINE = Memory AS
WITH checks AS (
    SELECT rid, module, dr, countIf(consumer > 0) AS actual,
           countIf(eligible AND (d.owner_id = 0 OR empty(d.owner) OR empty(u.owner))) AS unknowns,
           countIf(eligible AND (d.host_id, d.owner) != (u.host_id, u.owner)) AS outside,
           countIf(eligible AND leader AND consumer != rid) AS siblings
    FROM go_modules LEFT JOIN consumers USING (module)
    LEFT JOIN owners AS u ON u.owner_id = rid LEFT JOIN owners AS d ON d.owner_id = consumer
    GROUP BY rid, module, dr
)
SELECT rid FROM checks GROUP BY rid
HAVING countIf(actual != dr) = 0 AND sum(unknowns) = 0 AND sum(outside) = 0 AND sum(siblings) > 0;

CREATE TABLE repository_importance_build ENGINE = MergeTree ORDER BY repository_id
SETTINGS index_granularity = 1024 AS
WITH (SELECT count() FROM public_repos) AS population
SELECT rid AS repository_id, stars, forks, dependents, toFloat32(star_percent) AS attention_percent,
       toFloat32(usage_percent) AS package_percent, families, score, score_rank,
       package_flag, usage_leader, high_attention, toUInt8(rid IN internal_projects) AS internal_usage,
       -- Independent reasons can overlap. Each occupies a separate bit.
       toUInt8(package_flag + 2 * (usage_leader AND NOT internal_usage)
               + 4 * (families >= 2) + 8 * (families > 0 AND high_attention)) AS reasons,
       toUInt8(reasons > 0) AS critical,
       toUInt8(critical OR stars >= 11 OR high_attention OR usage_percent IS NOT NULL
               OR dependents >= 1000 OR families > 0) AS interesting,
       toUInt8((score_rank - 1) * 100 < population) AS top_one,
       toUInt8(if(top_one, intDiv((score_rank - 1) * 1000, population) + 1, 0)) AS top_tenths,
       -- Average the first and last positions of each tie before combining ranks.
       if(isNotNull(attention_percent), 1. / (1000 + (rank() OVER attention_order + count() OVER attention_order) / 2), 0.)
       + if(isNotNull(package_percent), 1. / (1000 + (rank() OVER usage_order + count() OVER usage_order) / 2), 0.)
       + if(families > 0, 0.5 / (1000 + (rank() OVER family_order + count() OVER family_order) / 2), 0.)
       + if(isNull(package_percent) AND dependents >= 100,
            1. / (1000 + (rank() OVER dependent_order + count() OVER dependent_order) / 2), 0.) AS display_score,
       (SELECT any(observation) FROM registries) AS observed
FROM metrics INNER JOIN score_ranks USING (score)
WHERE interesting OR top_one
WINDOW attention_order AS (ORDER BY attention_percent NULLS LAST),
       usage_order AS (ORDER BY package_percent NULLS LAST),
       family_order AS (ORDER BY families DESC),
       dependent_order AS (ORDER BY dependents DESC);

OPTIMIZE TABLE repository_importance_build FINAL;
SELECT uuid FROM system.tables WHERE database = currentDatabase() AND name = 'repository_importance_build';
