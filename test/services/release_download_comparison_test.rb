require "test_helper"
require_relative "../support/topic_mirror"

class ReleaseDownloadComparisonTest < ActiveSupport::TestCase
  include TopicMirror

  class FakeClickhouse
    attr_reader :queries

    def initialize(rows, failures: 0)
      @rows = rows
      @failures = failures
      @queries = []
    end

    def query(_sql, params)
      @queries << params
      if @failures.positive?
        @failures -= 1
        raise ClickhouseClient::Error, "ClickHouse HTTP 503"
      end
      @rows.select { |row| row["repository_id"].to_i.between?(params[:first], params[:last]) }
    end
  end

  setup do
    @host = create(:github_host)
    @now = Time.utc(2027, 1, 1)
  end

  def repository(**attributes)
    create(:repository, host: @host, private: false, tags_last_synced_at: @now - 1.day, **attributes)
  end

  def release(repository, assets, **attributes)
    create(:release, repository: repository, assets: assets, last_synced_at: @now - 1.day, published_at: @now - 1.month, **attributes)
  end

  def asset(id, downloads, name = "app-#{id}.zip")
    { id: id, name: name, download_count: downloads }
  end

  def importance(repository, critical: 0, interesting: 1)
    { "repository_id" => repository.id.to_s, "critical" => critical, "interesting" => interesting, "observed" => "2026-12-31" }
  end

  def compare(rows = [], client: FakeClickhouse.new(rows), **options)
    ReleaseDownloadComparison.new(client: client, now: @now, **options).run
  end

  def names(rows)
    rows.pluck(:full_name)
  end

  test "ranks repositories by downloads and lists those outside both groups" do
    critical, interesting, top_one, absent = Array.new(4) { repository }
    [[critical, 400], [interesting, 300], [top_one, 200], [absent, 100]].each { |repo, count| release(repo, [asset(repo.id, count)]) }

    report = compare([importance(critical, critical: 1), importance(interesting), importance(top_one, interesting: 0)])
    ranking = report[:rankings][:downloads]

    assert_equal [critical, interesting, top_one, absent].map(&:full_name), names(ranking[:highest])
    assert_equal [top_one, absent].map(&:full_name), names(ranking[:highest_outside_groups])
    assert_equal({ "critical" => 1, "interesting" => 1, "neither" => 2 }, ranking[:groups])
    assert_equal({ repositories: 2, downloads: 300 }, report[:groups]["neither"])
    assert_equal ["2026-12-31"], report[:importance_snapshots]
  end

  test "counts each asset ID once using its latest sync and ignores drafts" do
    repo = repository
    release(repo, [asset(1, 50), asset(2, 5)], last_synced_at: @now - 2.days)
    release(repo, [asset(1, 40)], last_synced_at: @now - 1.day)
    release(repo, [asset(3, 1_000)], draft: true)

    row = compare[:rankings][:downloads][:highest].sole
    assert_equal 45, row[:downloads]
    assert_equal 2, row[:distinct_assets]
    assert_equal 2, row[:releases]
  end

  test "uses the newer count when two syncs fall within the same second" do
    repo = repository
    release(repo, [asset(1, 50)], last_synced_at: @now - 1.day + 0.1)
    release(repo, [asset(1, 40)], last_synced_at: @now - 1.day + 0.2)

    assert_equal 40, compare[:rankings][:downloads][:highest].sole[:downloads]
  end

  test "treats duplicate rows for one GitHub release as a single release" do
    repo = repository
    release(repo, [asset(1, 100), asset(2, 80)], uuid: "123", last_synced_at: @now - 2.days)
    release(repo, [asset(1, 90)], uuid: "123", last_synced_at: @now - 1.day)
    release(repo, [asset(3, 5)], uuid: nil)
    release(repo, [asset(4, 6)], uuid: nil)

    row = compare[:rankings][:downloads][:highest].sole
    assert_equal 181, row[:downloads]
    assert_equal 101, row[:largest_asset_per_release]
    assert_equal 3, row[:releases]
  end

  test "separates missing data from zero downloads" do
    repository(tags_last_synced_at: nil)
    repository
    draft_only = repository
    release(draft_only, [asset(1, 9)], draft: true)
    release(repository, [])
    release(repository, [{ id: 2, name: "app.zip" }])
    release(repository, nil)
    release(repository, [asset(3, 0)])
    partial = repository
    release(partial, [asset(4, 7), { id: 5, name: "other.zip", download_count: nil }])

    report = compare
    assert_equal({ never_checked: 1, no_published_releases: 2, no_assets: 1, missing_counts: 2, zero_downloads: 1, downloaded: 1 },
                 report[:coverage])
    assert_equal 1, report[:data_quality][:partly_missing_counts]
    assert_equal 1, report[:rankings][:downloads][:highest].sole[:missing_counts]
  end

  test "uses the latest successful check to decide whether counts are stale" do
    unchanged = repository(tags_last_synced_at: @now - 1.day)
    stale = repository(tags_last_synced_at: @now - 2.months)
    direct = repository(tags_last_synced_at: nil)
    release(unchanged, [asset(1, 30)], last_synced_at: @now - 1.year)
    release(stale, [asset(2, 20)], last_synced_at: @now - 1.year)
    release(direct, [asset(3, 10)], last_synced_at: @now - 1.day)

    report = compare
    assert_equal [false, true, false], report[:rankings][:downloads][:highest].pluck(:stale)
    assert_equal 1, report[:data_quality][:stale]
  end

  test "flags repositories with more releases than one sync reads" do
    at_limit = repository
    over_limit = repository
    [[at_limit, 1_000], [over_limit, 1_001]].each do |repo, count|
      Release.insert_all(Array.new(count) do |i|
        { repository_id: repo.id, uuid: i.to_s, tag_name: "v#{i}", assets: [asset("#{repo.id}-#{i}", 1)], published_at: @now, created_at: @now, updated_at: @now }
      end)
    end

    report = compare
    assert_equal({ over_limit.full_name => true, at_limit.full_name => false },
                 report[:rankings][:downloads][:highest].to_h { |row| [row[:full_name], row[:over_sync_limit]] })
    assert_equal 1, report[:data_quality][:over_sync_limit]
  end

  test "ranks again without update checks and older releases" do
    updater = repository
    old = repository
    release(updater, [asset(1, 900, "version.txt"), asset(2, 60, "setup.exe"), asset(3, 40, "portable.zip")])
    release(old, [asset(4, 500)], published_at: @now - 5.years)

    report = compare
    rankings = report[:rankings]
    assert_equal [updater, old].map(&:full_name), names(rankings[:downloads][:highest])
    assert_equal [old, updater].map(&:full_name), names(rankings[:downloads_without_metadata][:highest])
    assert_equal [updater.full_name], names(rankings[:recent_release_downloads][:highest])
    assert_equal 1, rankings[:recent_release_downloads][:shared_with_downloads]
    assert_equal({ installer: 60, metadata: 900, other: 40 }, rankings[:downloads][:highest].first[:downloads_by_kind])
    assert_equal 60, rankings[:downloads][:highest].first[:largest_asset_per_release]
    assert_equal({ 2022 => { repositories: 1, downloads: 500 }, 2026 => { repositories: 1, downloads: 1_000 } }, report[:first_release_years])
  end

  test "recognises update manifests, checksums and signatures" do
    %w[version.txt latest-mac.yml app.dmg.blockmap SHA256SUMS app.sha256sum app.sha512sum app.md5sum app.sha384 app.exe.sig appcast.xml RELEASES].each do |name|
      assert_equal :metadata, ReleaseDownloadComparison.asset_kind(name), name
    end
    %w[app.dmg app.EXE app.AppImage app.deb].each { |name| assert_equal :installer, ReleaseDownloadComparison.asset_kind(name), name }
    ["lgw2.zip", "app.tar.gz", "versions.zip", nil].each { |name| assert_equal :other, ReleaseDownloadComparison.asset_kind(name) }
  end

  test "reads asset labels containing escaped null characters" do
    release(repository, [asset(1, 12).merge(label: "a\u0000b")])

    assert_equal 12, compare[:rankings][:downloads][:highest].sole[:downloads]
  end

  test "excludes private, removed, hidden and non-GitHub repositories" do
    hidden = repository
    create(:owner, host: @host, login: hidden.owner, hidden: true)
    excluded = [hidden, repository(private: true), repository(status: "Removed"),
                create(:repository, host: create(:gitlab_host), private: false)]
    excluded.each { |repo| release(repo, [asset(repo.id, 10)]) }

    report = compare
    assert_empty report[:rankings][:downloads][:highest]
    assert_equal 0, report[:coverage].values.sum
  end

  test "respects the limit and ID range across several windows" do
    repos = Array.new(5) { |i| repository.tap { |repo| release(repo, [asset(repo.id, (i + 1) * 10)]) } }
    seen = []
    client = FakeClickhouse.new([])
    original = ReleaseDownloadComparison::WINDOW
    silence_warnings { ReleaseDownloadComparison.const_set(:WINDOW, 1) }
    report = compare(client: client, limit: 1, after_id: repos.first.id, until_id: repos[3].id, progress: ->(id, *) { seen << id })

    assert_equal repos[1..3].map(&:id), seen
    assert_equal repos[1..3].map { |repo| [repo.id, repo.id] }, client.queries.map { |query| query.values_at(:first, :last) }
    assert_equal [repos[3].full_name], names(report[:rankings][:downloads][:highest])
    assert_equal({ repositories: 3, downloads: 90 }, report[:groups]["neither"])
  ensure
    silence_warnings { ReleaseDownloadComparison.const_set(:WINDOW, original) }
  end

  test "retries brief ClickHouse failures and raises persistent ones" do
    repo = repository
    release(repo, [asset(1, 10)])
    ReleaseDownloadComparison.any_instance.stubs(:sleep)

    report = compare(client: FakeClickhouse.new([importance(repo)], failures: 2))
    assert_equal 1, report[:groups]["interesting"][:repositories]
    assert_raises(ClickhouseClient::Error) { compare(client: FakeClickhouse.new([], failures: 3)) }
  end

  test "rejects invalid limits" do
    [0, 1_001].each { |limit| assert_raises(ArgumentError) { compare(limit: limit) } }
    assert_raises(ArgumentError) { compare(after_id: -1) }
  end

  test "reads groups from the published ClickHouse table" do
    setup_clickhouse
    critical = repository
    absent = repository
    [critical, absent].each { |repo| release(repo, [asset(repo.id, 10)]) }
    execute("CREATE TABLE repository_importance (repository_id Int64, critical UInt8, interesting UInt8, observed Date) ENGINE=MergeTree ORDER BY repository_id")
    execute("INSERT INTO repository_importance VALUES (#{critical.id}, 1, 1, '2026-12-31')")

    report = compare(client: @client, database: @database)
    assert_equal [critical.full_name, absent.full_name], names(report[:rankings][:downloads][:highest])
    assert_equal %w[critical neither], report[:rankings][:downloads][:highest].pluck(:importance)
    assert_equal ["2026-12-31"], report[:importance_snapshots]
  ensure
    teardown_clickhouse
  end
end
