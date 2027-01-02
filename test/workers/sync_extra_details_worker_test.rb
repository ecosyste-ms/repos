require 'test_helper'
require 'rake'

class SyncExtraDetailsWorkerTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('repositories:flush_tag_checks')
    SidekiqUniqueJobs.config.stubs(:lock_prefix).returns("extra-tags:#{SecureRandom.uuid}")
    Sidekiq::Testing.server_middleware { |chain| chain.add SidekiqUniqueJobs::Middleware::Server }
    REDIS.del(GithubTagChecks::PENDING)
    DownloadGithubTagsWorker.clear
    DownloadTagsWorker.clear
    @repo = create(:github_repository, files_changed: true, pushed_at: 1.hour.ago, tags_last_synced_at: 2.days.ago)
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil)
    Hosts::Github.any_instance.stubs(:get_file_list).returns(['README.md'])
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: @repo.download_url })
      .to_return(body: { status: 'complete', results: { manifests: [] } }.to_json)
    @page = { refs: { nodes: [], pageInfo: { hasNextPage: false } }, releases: { totalCount: 0 } }
    @tags = stub_request(:post, 'https://api.github.com/graphql')
      .to_return(headers: { 'Content-Type' => 'application/json' }, body: { data: { repository: @page, "r#{@repo.id}" => @page } }.to_json)
  end

  teardown do
    Sidekiq::Testing.server_middleware { |chain| chain.remove SidekiqUniqueJobs::Middleware::Server }
    REDIS.del(GithubTagChecks::PENDING)
    DownloadGithubTagsWorker.clear
    DownloadTagsWorker.clear
  end

  def flush_checks
    Rake::Task['repositories:flush_tag_checks'].execute
    DownloadGithubTagsWorker.drain
  end

  test 'a recent tag check leaves dependency and metadata imports intact' do
    @repo.update_column(:tags_last_synced_at, 1.month.ago + 1.minute)
    SyncExtraDetailsWorker.new.perform(@repo.id)
    flush_checks

    assert_not_requested @tags
    assert @repo.reload.dependencies_parsed_at
    assert_equal 'README.md', @repo.metadata.dig('files', 'readme')
    refute @repo.files_changed?
  end

  test 'a first sync and a later push after a month both check tags' do
    @repo.update_column(:tags_last_synced_at, nil)
    SyncExtraDetailsWorker.new.perform(@repo.id)
    assert_not_requested @tags
    flush_checks
    assert_requested @tags, times: 1

    assert @repo.reload.tags_last_synced_at

    @repo.update_columns(files_changed: true, pushed_at: Time.current, tags_last_synced_at: 1.month.ago - 1.minute)
    SyncExtraDetailsWorker.new.perform(@repo.id)
    flush_checks
    assert_requested @tags, times: 2
  end

  test 'another push retries a GraphQL error even when releases succeeded' do
    @repo.update_column(:tags_last_synced_at, nil)
    stub_request(:post, 'https://api.github.com/graphql').to_return(headers: { 'Content-Type' => 'application/json' }, body: { errors: [{ message: 'Unavailable' }] }.to_json)
    Hosts::Github.any_instance.stubs(:fetch_releases).returns([[], true])

    2.times do
      @repo.update_columns(files_changed: true, pushed_at: Time.current)
      SyncExtraDetailsWorker.new.perform(@repo.id)
      flush_checks
      assert_equal [@repo.id], DownloadTagsWorker.jobs.sole['args']
      DownloadTagsWorker.drain
      assert_nil @repo.reload.tags_last_synced_at
    end
    assert_requested @tags, times: 4
  end

  test 'an ignored release error leaves tags due for the next push' do
    @repo.update_column(:tags_last_synced_at, nil)
    stub_request(:post, 'https://api.github.com/graphql').to_return(
      headers: { 'Content-Type' => 'application/json' },
      body: { data: { "r#{@repo.id}" => @page.merge(releases: { totalCount: 1 }) } }.to_json
    )
    releases = stub_request(:get, "https://api.github.com/repos/#{@repo.full_name}/releases")
      .with(query: { per_page: '100' }).to_return(status: 502).then.to_return(headers: { 'Content-Type' => 'application/json' }, body: '[]')

    SyncExtraDetailsWorker.new.perform(@repo.id)
    flush_checks
    assert_nil @repo.reload.tags_last_synced_at
    @repo.update_columns(files_changed: true, pushed_at: Time.current)
    SyncExtraDetailsWorker.new.perform(@repo.id)
    flush_checks
    assert_requested releases, times: 2
    assert @repo.reload.tags_last_synced_at
  end

  test 'a partial flush schedules one batch of ten and retains the rest' do
    repos = create_list(:repository, 12, host: @repo.host, files_changed: true, pushed_at: 1.hour.ago,
                        dependencies_parsed_at: Time.current)
    repos.each { |repo| SyncExtraDetailsWorker.new.perform(repo.id) }
    Sidekiq::Queue.any_instance.stubs(:size).returns(59, 0)

    Rake::Task['repositories:flush_tag_checks'].execute
    assert_equal 10, DownloadGithubTagsWorker.jobs.sole['args'].first.size
    Rake::Task['repositories:flush_tag_checks'].execute
    assert_equal repos.map(&:id).sort, DownloadGithubTagsWorker.jobs.flat_map { |job| job['args'].first }.sort
    assert_not_requested @tags
  end

  test 'two pushes coalesce and a newer event sync satisfies the pending check' do
    @repo.update_column(:tags_last_synced_at, nil)
    2.times do
      @repo.update_column(:files_changed, true)
      SyncExtraDetailsWorker.new.perform(@repo.id)
    end
    Rake::Task['repositories:flush_tag_checks'].execute
    assert_equal [@repo.id], DownloadGithubTagsWorker.jobs.sole['args'].first
    @repo.update_column(:tags_last_synced_at, Time.current)
    DownloadGithubTagsWorker.drain
    assert_not_requested @tags
  end

  test 'a GitHub pause leaves checks pending until the next flush' do
    GithubTagChecks.enqueue(@repo.id)
    GithubTokenPool.new.pause_globally(90)
    flush_checks
    assert_not_requested @tags
    assert_equal [@repo.id.to_s], REDIS.smembers(GithubTagChecks::PENDING)

    REDIS.del(GithubTokenPool::GLOBAL_PAUSE_KEY)
    Rake::Task['repositories:flush_tag_checks'].execute
    assert_equal [@repo.id], DownloadGithubTagsWorker.jobs.sole['args'].first
  ensure
    REDIS.del(GithubTokenPool::GLOBAL_PAUSE_KEY)
  end

  test 'a concurrent enqueue can fill the tags queue during a flush' do
    20.times { |i| GithubTagChecks.enqueue(i + 1) }
    Sidekiq::Queue.any_instance.stubs(:size).returns(58, 58, 60)

    Rake::Task['repositories:flush_tag_checks'].execute

    assert_equal 10, DownloadGithubTagsWorker.jobs.sole['args'].first.size
    assert_equal 10, REDIS.scard(GithubTagChecks::PENDING)
  end

  test 'busy tag queues and rejected enqueues leave pending IDs for the next flush' do
    @repo.update_column(:tags_last_synced_at, nil)
    SyncExtraDetailsWorker.new.perform(@repo.id)
    Sidekiq::Queue.any_instance.stubs(:size).returns(100, 0, 0)
    flush_checks
    assert_not_requested @tags
    DownloadGithubTagsWorker.stubs(:perform_async).returns(nil)
    flush_checks
    DownloadGithubTagsWorker.unstub(:perform_async)
    flush_checks
    assert_requested @tags, times: 1
    assert @repo.reload.tags_last_synced_at
  end

  test 'a recent check does not suppress GitLab tags on a push' do
    repo = create(:gitlab_repository, files_changed: true, pushed_at: 1.hour.ago,
                  dependencies_parsed_at: Time.current, tags_last_synced_at: 1.day.ago)
    Hosts::Gitlab.any_instance.stubs(:get_file_list).returns([])
    Hosts::Gitlab.any_instance.expects(:download_tags).with(repo).returns(true)

    SyncExtraDetailsWorker.new.perform(repo.id)
  end

  test 'a GitLab challenge retries only the tag import' do
    repo = create(:gitlab_repository, files_changed: true, pushed_at: 1.hour.ago,
                  dependencies_parsed_at: Time.current, tags_last_synced_at: nil)
    Hosts::Gitlab.any_instance.stubs(:get_file_list).returns([])
    Hosts::Gitlab.any_instance.stubs(:api_token).returns(nil)
    stub_request(:get, "#{repo.host.url}/api/v4/projects/#{CGI.escape(repo.full_name)}/repository/tags?search=&per_page=100&page=1")
      .to_return(status: 503, body: '<html><title>One moment...</title>')
    Scorecard.stubs(:sync_enabled?).returns(true)
    SyncScorecardWorker.expects(:perform_async).with(repo.id)

    SyncExtraDetailsWorker.new.perform(repo.id)

    assert_equal [repo.id], DownloadTagsWorker.jobs.sole['args']
    refute repo.reload.files_changed?
    assert_nil repo.tags_last_synced_at
  end

  test 'a forced sync checks tags even after a recent check' do
    @repo.sync_extra_details(force: true)
    assert_requested @tags, times: 1
  end
end
