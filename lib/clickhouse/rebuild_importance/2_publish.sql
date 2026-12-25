-- Pass the UUID returned by 1_build.sql as --param_candidate and set the minimum
-- expected row counts with --param_min_rows and --param_min_critical.
-- Stop all publishers before recovery. If the candidate UUID is on _publishing,
-- rename it back to _build to retry. If it is live and _publishing still exists,
-- finish only the final DROP and RENAME to retain the old generation.
-- Leave unexpected UUIDs in place for inspection.
-- Before rolling back, verify that repository_importance_previous has display_score.
-- Otherwise roll back Rails first or publish another compatible build.
SELECT throwIf(count() != 1, 'Unexpected importance candidate')
FROM system.tables WHERE database = currentDatabase() AND name = 'repository_importance_build'
  AND uuid = {candidate:UUID};

SELECT throwIf(count() = 0 OR count() < {min_rows:UInt64} OR count() != uniqExact(repository_id)
               OR uniqExact(_part) != 1 OR uniqExact(observed) != 1
               OR countIf(critical) < {min_critical:UInt64} OR countIf(critical) = 0
               OR countIf(high_attention) = 0 OR countIf(usage_leader) = 0
               OR countIf(families > 0) = 0 OR countIf(top_one) = 0
               OR countIf(display_score > 0) = 0
               OR countIf(NOT isFinite(display_score) OR display_score < 0) > 0
               OR countIf(critical AND NOT interesting) > 0
               OR countIf(internal_usage AND (critical OR NOT usage_leader)) > 0
               OR countIf(score_rank = 0 OR repository_id <= 0) > 0,
               'Incomplete importance candidate')
FROM repository_importance_build;

-- Only one publisher can claim the validated table. A delayed publisher could
-- claim a subsequent build, so check the UUID again under the exclusive name.
RENAME TABLE repository_importance_build TO repository_importance_publishing;
SELECT throwIf(count() != 1, 'Unexpected claimed importance candidate')
FROM system.tables WHERE database = currentDatabase() AND name = 'repository_importance_publishing'
  AND uuid = {candidate:UUID};

CREATE TABLE IF NOT EXISTS repository_importance AS repository_importance_publishing;
EXCHANGE TABLES repository_importance AND repository_importance_publishing;
DROP TABLE IF EXISTS repository_importance_previous;
RENAME TABLE repository_importance_publishing TO repository_importance_previous;
