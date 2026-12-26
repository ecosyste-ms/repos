SELECT toUInt64(repository_id), toUInt8(16 * ifNull(critical, 0) + ifNull(top_tenths, 0))
FROM repository_importance
WHERE critical OR top_one
ORDER BY repository_id
FORMAT RowBinary
