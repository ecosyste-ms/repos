require 'test_helper'

class GharchiveImporterTest < ActiveSupport::TestCase
  setup do
    @unique_jobs_enabled = SidekiqUniqueJobs.config.enabled
    SidekiqUniqueJobs.config.enabled = false
    @host = create(:github_host)
    [DownloadGithubTagsWorker, DownloadTagsWorker, PingWorker].each(&:clear)
  end

  teardown do
    [DownloadGithubTagsWorker, DownloadTagsWorker, PingWorker].each(&:clear)
    SidekiqUniqueJobs.config.enabled = @unique_jobs_enabled
  end

  test 'tag creation triggers one check without counting a release' do
    repo = create(:repository, host: @host, full_name: 'owner/repo', last_synced_at: Time.current)
    tag = { type: 'CreateEvent', repo: { name: 'owner/repo' }, payload: { ref_type: 'tag' } }
    stub_archive([tag, tag, tag.merge(repo: { name: 'owner/branch' }, payload: { ref_type: 'branch' })])

    assert GharchiveImporter.new(@host).import_hour(Date.new(2026, 11, 1), 3)
    assert_equal [['tags', [repo.id]]], DownloadGithubTagsWorker.jobs.map { |job| [job['queue'], job['args'].first] }
    assert_empty PingWorker.jobs
    assert_equal 0, Import.sole.releases_synced_count
  end

  test 'downloads tags for a repository with a release event' do
    repository = create(:repository, host: @host, full_name: 'owner/repo')
    stub_archive([{ type: 'ReleaseEvent', repo: { name: 'owner/repo' } }])

    assert GharchiveImporter.new(@host).import_hour(Date.new(2026, 11, 1), 3)

    assert_equal [repository.id], DownloadGithubTagsWorker.jobs.sole['args'].first
    assert_equal [['GitHub', 'owner/repo']], PingWorker.jobs.map { |job| job['args'] }
  end

  test 'does not download tags for a repository that only used the name previously' do
    repository = create(:repository, host: @host, full_name: 'owner/reused')
    repository.update!(full_name: 'owner/renamed')
    stub_archive([{ type: 'ReleaseEvent', repo: { name: 'owner/reused' } }])

    assert GharchiveImporter.new(@host).import_hour(Date.new(2026, 11, 1), 3)

    assert_empty DownloadGithubTagsWorker.jobs
    assert_equal [['GitHub', 'owner/reused']], PingWorker.jobs.map { |job| job['args'] }
  end

  test 'deduplicates case variants and preserves releases for recently synced repositories' do
    recent = create(:repository, host: @host, full_name: 'Owner/Recent', tags_last_synced_at: 1.minute.ago, last_synced_at: 1.hour.ago)
    create(:repository, host: @host, full_name: 'owner/old', last_synced_at: 8.days.ago)
    create(:repository, host: @host, full_name: 'owner/gone', status: 'Removed', last_synced_at: 1.hour.ago)
    stub_archive([
      { type: 'PushEvent', repo: { name: 'owner/recent' } },
      { type: 'ReleaseEvent', repo: { name: 'OWNER/Recent' } },
      { type: 'PushEvent', repo: { name: 'Owner/Old' } },
      { type: 'PushEvent', repo: { name: 'owner/old' } },
      { type: 'ReleaseEvent', repo: { name: 'owner/gone' } }
    ])

    assert GharchiveImporter.new(@host).import_hour(Date.new(2026, 11, 1), 3)
    assert_equal [['tags', [recent.id]]], DownloadGithubTagsWorker.jobs.map { |job| [job['queue'], job['args'].first] }
    assert_equal [['GitHub', 'Owner/Old'], ['GitHub', 'owner/gone']], PingWorker.jobs.pluck('args')
    assert_equal [3, 2], Import.sole.values_at(:repositories_synced_count, :releases_synced_count)
  end

  test 'preview stops after 100 relevant events without marking the hour imported' do
    events = 101.times.map { |i| { type: 'PushEvent', repo: { name: "owner/repo#{i}" } } }
    stub_archive([{ type: 'WatchEvent' }] + events)

    stats = GharchiveImporter.new.preview_hour(Date.new(2026, 11, 1), 3, limit: 100)
    assert_equal 100, stats[:ping_jobs]
    assert_empty PingWorker.jobs
    assert_empty Import.all

    assert GharchiveImporter.new.import_hour(Date.new(2026, 11, 1), 3)
    assert_equal 101, PingWorker.jobs.size
  end

  test 'keeps events across inflate boundaries and a final line without a newline' do
    stub_archive([
      { type: 'ReleaseEvent', repo: { name: 'owner/repo' }, payload: 'x' * 50_000 },
      { type: 'PushEvent', repo: { name: 'owner/new' } }
    ])

    assert GharchiveImporter.new.import_hour(Date.new(2026, 11, 1), 3)
    assert_equal [2, 1], Import.sole.values_at(:repositories_synced_count, :releases_synced_count)
  end

  test 'keeps valid events on both sides of a malformed JSON line' do
    push = { type: 'PushEvent', repo: { name: 'owner/push' } }.to_json
    release = { type: 'ReleaseEvent', repo: { name: 'owner/release' } }.to_json
    body = ActiveSupport::Gzip.compress([push, '{broken', release].join("\n"))
    stub_request(:get, 'https://data.gharchive.org/2026-11-01-3.json.gz').to_return(body: body)

    assert GharchiveImporter.new.import_hour(Date.new(2026, 11, 1), 3)
    assert_equal [['GitHub', 'owner/push'], ['GitHub', 'owner/release']], PingWorker.jobs.pluck('args')
    assert_equal [2, 1], Import.sole.values_at(:repositories_synced_count, :releases_synced_count)
  end

  test 'truncated gzip does not enqueue a partial import' do
    event = { type: 'PushEvent', repo: { name: 'owner/repo' } }.to_json
    body = ActiveSupport::Gzip.compress((event + "\n") * 1_000)
    stub_request(:get, 'https://data.gharchive.org/2026-11-01-3.json.gz').to_return(body: body[0...-5])

    refute GharchiveImporter.new(@host).import_hour(Date.new(2026, 11, 1), 3)
    refute Import.sole.success
    assert_empty PingWorker.jobs
  end

  def stub_archive(events)
    body = ActiveSupport::Gzip.compress(events.map(&:to_json).join("\n"))
    stub_request(:get, 'https://data.gharchive.org/2026-11-01-3.json.gz').to_return(status: 200, body: body)
  end
end
