class RepositoryImportance
  SYNC_BATCHES = { "critical" => 330, "interesting" => 1_360 }.freeze
  SYNC_QUEUES = { "critical" => "critical", "interesting" => "default" }.freeze
  SYNC_INTERVALS = { "critical" => 1.day, "interesting" => 1.week }.freeze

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

  def self.due_for_sync(group)
    Repository.visible_for_listing.where("repositories.last_synced_at IS NULL OR repositories.last_synced_at <= ?", SYNC_INTERVALS.fetch(group).ago)
  end

  def self.sync_ids(group, cursor:, limit:, client: ClickhouseClient.from_env, database: "repos_importance")
    raise ArgumentError, "Unknown importance group" unless SYNC_BATCHES.key?(group)

    rows = client.query(<<~SQL, database: database, cursor: cursor, limit: limit)
      SELECT repository_id
      FROM {database:Identifier}.repository_importance
      WHERE #{group == "critical" ? "critical" : "interesting AND NOT critical"}
        AND repository_id > {cursor:Int64}
      ORDER BY repository_id
      LIMIT {limit:UInt64}
    SQL
    rows.map { |row| Integer(row.fetch("repository_id")) }
  end

  def self.enqueue_sync_batch(group, client: ClickhouseClient.from_env, database: "repos_importance")
    process_batch(group, "importance_sync", client, database) do |ids|
      due = due_for_sync(group).where(id: ids).pluck(:id)
      SyncImportantRepositoryWorker.set(queue: SYNC_QUEUES.fetch(group)).perform_bulk(due.map { |id| [id, group] }) if due.any?
      due.size
    end
  end

  def self.due_for_tags(group)
    Repository.visible_for_listing
      .where("repositories.tags_last_synced_at IS NULL OR repositories.tags_last_synced_at <= ?", SYNC_INTERVALS.fetch(group).ago)
      .where("lower(hosts.kind) IN (?)", %w[github gitlab gitea forgejo bitbucket])
  end

  def self.enqueue_tag_batch(group, client: ClickhouseClient.from_env, database: "repos_importance")
    process_batch(group, "importance_tags", client, database) do |ids|
      due = due_for_tags(group).where(id: ids).pluck(:id, "hosts.kind")
      github, others = due.partition { |_, kind| kind.casecmp?("github") }
      batches = github.map(&:first).sort.each_slice(Hosts::Github::TAG_BATCH_SIZE).map { |batch| [batch, group] }
      DownloadGithubTagsWorker.perform_bulk(batches) if batches.any?
      DownloadTagsWorker.perform_bulk(others.map { |id, _| [id, group] }) if others.any?
      due.size
    end
  end

  def self.process_batch(group, purpose, client, database)
    limit = SYNC_BATCHES.fetch(group)
    key = "repositories:#{purpose}:#{group}"
    ids = sync_ids(group, cursor: REDIS.get(key).to_i, limit: limit, client: client, database: database)
    result = yield ids
    REDIS.set(key, ids.size < limit ? 0 : ids.last)
    result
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
