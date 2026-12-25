class RepositoryImportance
  COLUMNS = "critical, interesting, top_one, reasons, attention_percent, package_percent, score_rank, observed"
  FILTERS = { nil => "1", "critical" => "critical", "interesting" => "interesting", "top" => "top_one" }.freeze
  REASONS = {
    1 => "critical_package",
    2 => "top_package_usage",
    4 => "multiple_distribution_families",
    8 => "distribution_and_high_attention"
  }.freeze

  def self.labels(ids, client: nil, database: "repos_importance")
    return {} if ids.empty? || (client.nil? && ENV["CLICKHOUSE_URL"].blank?)

    client ||= ClickhouseClient.from_env
    rows = client.query(<<~SQL, database: database, ids: ids.to_json)
      SELECT repository_id, critical, top_tenths
      FROM {database:Identifier}.repository_importance
      WHERE repository_id IN {ids:Array(Int64)} AND (critical OR top_one)
    SQL
    rows.to_h do |row|
      [Integer(row.fetch("repository_id")), { critical: row.fetch("critical") == 1, tenths: row.fetch("top_tenths") }]
    end
  rescue ClickhouseClient::Error, Faraday::Error, JSON::ParserError, KeyError => error
    Rails.error.report(error, handled: true)
    {}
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
