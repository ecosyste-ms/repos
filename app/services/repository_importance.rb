class RepositoryImportance
  COLUMNS = "critical, interesting, top_one, reasons, attention_percent, package_percent, score_rank, observed"
  FILTERS = { nil => "1", "critical" => "critical", "interesting" => "interesting", "top" => "top_one" }.freeze
  REASONS = {
    1 => "critical_package",
    2 => "top_package_usage",
    4 => "multiple_distribution_families",
    8 => "distribution_and_high_attention"
  }.freeze

  BADGES = RepositoryBadges.new(Rails.root.join("data/importance/badges.bin"))

  def self.labels(ids)
    BADGES.labels(ids)
  end

  def self.find(id, client: ClickhouseClient.from_env, database: "repos_importance")
    row = client.query(<<~SQL, database: database, id: id).first
      SELECT #{COLUMNS}
      FROM {database:Identifier}.repository_importance
      WHERE repository_id = {id:Int64}
      LIMIT 1
    SQL
    attributes(row) if row
  end

  def self.ranked(group, page, client: ClickhouseClient.from_env, database: "repos_importance")
    params = { database: database, limit: page.limit + 1, offset: page.offset }
    rows = client.query(<<~SQL, params)
      SELECT repository_id, #{COLUMNS}
      FROM {database:Identifier}.repository_importance
      WHERE #{FILTERS.fetch(group)}
      ORDER BY display_score DESC, score_rank, repository_id
      LIMIT {limit:UInt64} OFFSET {offset:UInt64}
    SQL
    page.finalize(rows.size)
    rows.first(page.limit).to_h { |row| [Integer(row.fetch("repository_id")), attributes(row)] }
  end

  def self.attributes(row)
    {
      critical: row.fetch("critical") == 1,
      interesting: row.fetch("interesting") == 1,
      top_one_percent: row.fetch("top_one") == 1,
      critical_reasons: REASONS.filter_map { |bit, reason| reason if row.fetch("reasons").anybits?(bit) },
      attention_percent: row.fetch("attention_percent"),
      package_usage_percent: row.fetch("package_percent"),
      global_rank: Integer(row.fetch("score_rank")),
      observed_on: row.fetch("observed")
    }
  end
end
