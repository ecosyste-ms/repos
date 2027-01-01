# Compares GitHub release asset downloads with the published importance groups. Read only.
class ReleaseDownloadComparison
  WINDOW = 10_000
  ROW_BLOCK = 200
  STALE_AFTER = 1.month
  # A sync reads ten pages of 100 releases, so counts on older releases stop changing.
  SYNCED_RELEASES = 1_000
  GROUPS = %w[critical interesting neither].freeze
  METRICS = %i[downloads downloads_without_metadata recent_release_downloads].freeze
  COVERAGE = %i[
    never_checked no_published_releases no_assets missing_counts zero_downloads downloaded
  ].freeze

  INSTALLER = /\.(apk|appimage|deb|dmg|exe|flatpak|msi|msix|msixbundle|pkg|rpm|snap)\z/i
  METADATA = /
    \.(asc|blockmap|cdx|crt|json|md5(sum)?|minisig|pem|sbom|sha\d+(sum)?|sig|sigstore|spdx|txt|yaml|yml)\z
    | \A(appcast.*\.xml|(sha\d+|md5)sums?|checksums?|releases|version)\z
  /ix

  def self.asset_kind(name)
    case name.to_s
    when METADATA then :metadata
    when INSTALLER then :installer
    else :other
    end
  end

  def initialize(limit: 100, after_id: 0, until_id: nil, now: Time.current, progress: nil,
                 client: ClickhouseClient.from_env, database: "repos_importance")
    raise ArgumentError, "limit must be between 1 and 1000" unless limit.between?(1, 1_000)
    raise ArgumentError, "after_id must not be negative" if after_id.negative?

    @limit = limit
    @after_id = after_id
    @until_id = until_id
    @now = now
    @progress = progress
    @client = client
    @database = database
    @coverage = COVERAGE.index_with(0)
    @quality = { stale: 0, over_sync_limit: 0, partly_missing_counts: 0 }
    @totals = GROUPS.index_with { { repositories: 0, downloads: 0 } }
    @cohorts = Hash.new { |hash, year| hash[year] = { repositories: 0, downloads: 0 } }
    @overall = METRICS.index_with { [] }
    @outside = METRICS.index_with { [] }
    @snapshots = Set.new
  end

  def run
    last_id = @until_id || Repository.maximum(:id) || 0
    cursor = @after_id
    while (first = Repository.where("id > ? AND id <= ?", cursor, last_id).minimum(:id))
      cursor = [first + WINDOW - 1, last_id].min
      scan(first..cursor)
      @progress&.call(cursor, last_id, @coverage)
    end
    report(last_id)
  end

  def scan(ids)
    checks = repositories.where(id: ids).pluck(:id, :tags_last_synced_at).to_h
    return if checks.empty?

    rows = []
    with_releases = Set.new
    each_repository_releases(ids) do |id, releases|
      next unless checks.key?(id)

      with_releases.add(id)
      row = summarize(id, releases, checks[id])
      rows << row if row
    end
    checks.each do |id, checked_at|
      next if with_releases.include?(id)

      @coverage[checked_at ? :no_published_releases : :never_checked] += 1
    end
    return if rows.empty?

    groups = importance_groups(ids)
    rows.each { |row| record(row.merge(importance: groups.fetch(row[:repository_id], "neither"))) }
  end

  def repositories
    Repository.visible_for_listing.where("lower(hosts.kind) = 'github'")
  end

  # Assets are parsed in Ruby because Postgres rejects escaped null characters in asset labels.
  def each_repository_releases(ids)
    scope = Release.where(repository_id: ids).where("draft IS NOT TRUE").order(:repository_id)
      .select("coalesce(uuid, 'row-' || id) AS release_key, repository_id, assets::text AS assets_json",
              "(extract(epoch FROM last_synced_at) * 1000000)::bigint AS synced_microseconds",
              "extract(epoch FROM coalesce(published_at, created_at))::bigint AS published_epoch")
    current = nil
    releases = nil
    scope.each_row(block_size: ROW_BLOCK) do |row|
      id = row["repository_id"].to_i
      if id != current
        yield current, releases if current
        current = id
        releases = ReleaseTotals.new
      end
      releases.add(row)
    end
    yield current, releases if current
  end

  # Keeps the latest count for each asset ID without holding every release body or asset in memory.
  class ReleaseTotals
    attr_reader :assets, :missing_counts, :first_published

    def initialize
      @assets = {}
      @release_keys = Set.new
      @missing_counts = 0
      @first_published = nil
      @last_synced = nil
    end

    # Duplicate rows can share a GitHub release ID until the next cleanup.
    def count
      @release_keys.size
    end

    def last_synced
      @last_synced && @last_synced / 1_000_000
    end

    def add(row)
      release_key = row["release_key"]
      synced = row["synced_microseconds"]&.to_i
      published = row["published_epoch"].to_i
      @release_keys.add(release_key)
      @first_published = [@first_published, published].compact.min
      @last_synced = [@last_synced, synced].compact.max

      parsed = row["assets_json"] && JSON.parse(row["assets_json"])
      return @missing_counts += 1 unless parsed.is_a?(Array)

      parsed.each { |asset| add_asset(asset, release_key, synced.to_i, published) }
    end

    def add_asset(asset, release_key, synced, published)
      key = asset["id"] || asset["browser_download_url"] if asset.is_a?(Hash)
      downloads = asset["download_count"] if key
      return @missing_counts += 1 unless downloads.is_a?(Integer) && !downloads.negative?

      previous = @assets[key]
      return if previous && ([previous[:synced], previous[:downloads]] <=> [synced, downloads]) >= 0

      @assets[key] = { name: asset["name"], downloads: downloads, release_key: release_key, synced: synced, published: published }
    end
  end

  def summarize(id, releases, checked_at)
    checked_epoch = [checked_at&.to_i, releases.last_synced].compact.max
    stale = checked_epoch.nil? || checked_epoch < (@now - STALE_AFTER).to_i
    over_limit = releases.count > SYNCED_RELEASES
    @quality[:stale] += 1 if stale
    @quality[:over_sync_limit] += 1 if over_limit

    assets = releases.assets.values
    if assets.empty?
      @coverage[releases.missing_counts.positive? ? :missing_counts : :no_assets] += 1
      return
    end
    @quality[:partly_missing_counts] += 1 if releases.missing_counts.positive?

    downloads = assets.sum { |asset| asset[:downloads] }
    @coverage[downloads.zero? ? :zero_downloads : :downloaded] += 1
    return if downloads.zero?

    kinds = { installer: 0, metadata: 0, other: 0 }
    assets.each { |asset| kinds[self.class.asset_kind(asset[:name])] += asset[:downloads] }
    recent_cutoff = (@now - 1.year).to_i
    {
      repository_id: id,
      downloads: downloads,
      downloads_without_metadata: downloads - kinds[:metadata],
      recent_release_downloads: assets.sum { |asset| asset[:published] >= recent_cutoff ? asset[:downloads] : 0 },
      largest_asset_per_release: largest_asset_per_release(assets),
      downloads_by_kind: kinds,
      distinct_assets: assets.size,
      missing_counts: releases.missing_counts,
      releases: releases.count,
      first_release_on: Time.at(releases.first_published).utc.to_date,
      last_checked_at: checked_epoch && Time.at(checked_epoch).utc.iso8601,
      stale: stale,
      over_sync_limit: over_limit,
      top_assets: assets.max_by(5) { |asset| asset[:downloads] }.map { |asset| asset.slice(:name, :downloads) }
    }
  end

  # One installation can fetch several files, so also count only the most downloaded file in each release.
  def largest_asset_per_release(assets)
    assets.reject { |asset| self.class.asset_kind(asset[:name]) == :metadata }
      .group_by { |asset| asset[:release_key] }
      .sum { |_key, files| files.map { |file| file[:downloads] }.max }
  end

  def importance_groups(ids)
    rows = with_retries do
      @client.query(<<~SQL, database: @database, first: ids.first, last: ids.last)
        SELECT repository_id, critical, interesting, observed
        FROM {database:Identifier}.repository_importance
        WHERE repository_id BETWEEN {first:Int64} AND {last:Int64}
      SQL
    end
    rows.to_h do |row|
      @snapshots.add(row.fetch("observed"))
      group = if row.fetch("critical") == 1
        "critical"
      elsif row.fetch("interesting") == 1
        "interesting"
      else
        "neither"
      end
      [Integer(row.fetch("repository_id")), group]
    end
  end

  # A full scan makes many small queries, so one dropped connection shouldn't discard it.
  def with_retries
    attempts = 0
    begin
      yield
    rescue ClickhouseClient::Error, Faraday::Error
      attempts += 1
      raise if attempts == 3

      sleep attempts
      retry
    end
  end

  def record(row)
    group = row[:importance]
    [@totals[group], @cohorts[row[:first_release_on].year]].each do |bucket|
      bucket[:repositories] += 1
      bucket[:downloads] += row[:downloads]
    end
    METRICS.each do |metric|
      next unless row[metric].positive?

      keep(@overall[metric], row, metric)
      keep(@outside[metric], row, metric) if group == "neither"
    end
  end

  def keep(list, row, metric)
    list << row
    list.replace(highest(list, metric)) if list.size >= @limit * 2
  end

  def highest(list, metric)
    list.min_by(@limit) { |row| [-row[metric], row[:repository_id]] }
  end

  def report(last_id)
    overall = @overall.to_h { |metric, list| [metric, highest(list, metric)] }
    outside = @outside.to_h { |metric, list| [metric, highest(list, metric)] }
    details = repository_details((overall.values + outside.values).flatten.pluck(:repository_id).uniq)
    top_ids = overall.transform_values { |rows| rows.pluck(:repository_id) }

    {
      generated_at: @now.utc.iso8601,
      scanned_ids: { after: @after_id, until: last_id },
      importance_snapshots: @snapshots.sort,
      coverage: @coverage,
      data_quality: @quality,
      groups: @totals,
      first_release_years: @cohorts.sort.to_h,
      rankings: METRICS.index_with do |metric|
        {
          groups: GROUPS.index_with { |group| overall[metric].count { |row| row[:importance] == group } },
          shared_with_downloads: (top_ids[metric] & top_ids[:downloads]).size,
          highest: overall[metric].map { |row| describe(row, details) },
          highest_outside_groups: outside[metric].map { |row| describe(row, details) }
        }
      end
    }
  end

  def repository_details(ids)
    Repository.where(id: ids).includes(:host).to_h do |repository|
      [repository.id, {
        full_name: repository.full_name, host: repository.host.name, description: repository.description,
        homepage: repository.homepage, language: repository.language, size: repository.size,
        stars: repository.stargazers_count, fork: repository.fork, archived: repository.archived
      }]
    end
  end

  def describe(row, details)
    { repository_id: row[:repository_id] }.merge(details.fetch(row[:repository_id], {}), row)
  end
end
