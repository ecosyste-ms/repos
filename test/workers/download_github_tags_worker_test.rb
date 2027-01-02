require 'test_helper'
require 'rake'

class DownloadGithubTagsWorkerTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('repositories:sync_important')
    SidekiqUniqueJobs.config.stubs(:lock_prefix).returns("tag-refresh:#{SecureRandom.uuid}")
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil)
    @github = create(:github_host)
    @endpoint = 'https://api.github.com/graphql'
    @json = { 'Content-Type' => 'application/json' }
    [DownloadGithubTagsWorker, DownloadTagsWorker, ParseTagDependenciesWorker, SyncRepositoryWorker].each(&:clear)
  end

  teardown do
    [DownloadGithubTagsWorker, DownloadTagsWorker, ParseTagDependenciesWorker, SyncRepositoryWorker].each(&:clear)
  end

  test 'the Actions task skips subdirectory-only repositories by default' do
    previous = ENV.delete('GITHUB_ACTIONS_INCLUDE_SUBDIRECTORIES')
    root = project(full_name: 'org/root', tags_last_synced_at: 1.hour.ago)
    nested = project(full_name: 'org/nested')
    tag = create(:tag, repository: root)
    create(:tag, repository: nested)
    names = %w[org/root/setup org/root org/nested/.github/actions/build/ org/missing/build org/checkout/]
    Repository.stubs(:github_actions_package_names).returns(names.to_set)
    CronLock.expects(:acquire).yields

    Rake::Task['repositories:fetch_dependencies_for_github_actions_tags'].execute

    assert_not_requested :post, @endpoint
    assert_equal [[@github.id, 'org/checkout']], SyncRepositoryWorker.jobs.pluck('args')
    assert_equal [tag.id], ParseTagDependenciesWorker.jobs.sole['args']
  ensure
    ENV['GITHUB_ACTIONS_INCLUDE_SUBDIRECTORIES'] = previous
  end

  test 'the Actions task checks each repository once and parses outstanding tags even after a recent check' do
    previous = ENV['GITHUB_ACTIONS_INCLUDE_SUBDIRECTORIES']
    ENV['GITHUB_ACTIONS_INCLUDE_SUBDIRECTORIES'] = 'true'
    fresh = project(full_name: 'org/fresh', tags_last_synced_at: 1.hour.ago)
    pending = create(:tag, repository: fresh)
    create(:tag, repository: fresh, dependencies_parsed_at: Time.current)
    due = Array.new(11) { |i| project(full_name: "org/repo#{i}", owner: 'org', tags_last_synced_at: 1.day.ago) }
    names = due.map(&:full_name) + ['ORG/repo0/setup', 'org/fresh/setup', 'org/missing/build']
    Repository.stubs(:github_actions_package_names).returns(names.to_set)
    CronLock.expects(:acquire).yields
    queries = []
    stub_request(:post, @endpoint).to_return do |request|
      ids = JSON.parse(request.body)['query'].scan(/r(\d+): repository/).flatten.map(&:to_i)
      queries << ids
      data = ids.to_h { |id| ["r#{id}", page('v1')] }
      { headers: @json, body: { data: data }.to_json }
    end
    Hosts::Github.any_instance.stubs(:fetch_releases).returns([[], true])

    Rake::Task['repositories:fetch_dependencies_for_github_actions_tags'].execute

    assert_equal [10, 1], queries.map(&:size)
    assert_equal due.map(&:id).sort, queries.flatten.sort
    assert_equal [[@github.id, 'org/missing']], SyncRepositoryWorker.jobs.pluck('args')
    imported = Tag.where(repository: due).pluck(:id)
    assert_equal 11, imported.size
    assert_equal (imported + [pending.id]).sort, ParseTagDependenciesWorker.jobs.pluck('args').flatten.sort
  ensure
    ENV['GITHUB_ACTIONS_INCLUDE_SUBDIRECTORIES'] = previous
  end

  test 'the Actions task retries a failed alias individually before scheduling parses' do
    good = project
    bad = project
    Repository.stubs(:github_actions_package_names).returns([good.full_name, bad.full_name])
    CronLock.expects(:acquire).yields
    batch = { data: { "r#{good.id}" => page, "r#{bad.id}" => nil }, errors: [{ path: ["r#{bad.id}"] }] }
    stub_request(:post, @endpoint).to_return(headers: @json, body: batch.to_json)
    single = stub_request(:post, @endpoint).with { |r| JSON.parse(r.body)['query'].include?('{ repository(') }
      .to_return(headers: @json, body: { data: { repository: page('v2') } }.to_json)
    Hosts::Github.any_instance.stubs(:fetch_releases).returns([[], true])

    Rake::Task['repositories:fetch_dependencies_for_github_actions_tags'].execute

    assert_requested single, times: 1
    assert good.reload.tags_last_synced_at
    assert_equal [bad.tags.sole.id], ParseTagDependenciesWorker.jobs.sole['args']
  end

  [401, 503].each do |status|
    test "the Actions task retries a failed batch (#{status}) once per distinct repository" do
      repo = project
      RepositoryPreviousName.create!(host: @github, repository: repo, full_name: 'old/name')
      Repository.stubs(:github_actions_package_names).returns([repo.full_name, 'old/name'])
      CronLock.expects(:acquire).yields
      query = stub_request(:post, @endpoint).to_return(status: status).then
        .to_return(headers: @json, body: { data: { repository: page('v1') } }.to_json)
      Hosts::Github.any_instance.stubs(:fetch_releases).returns([[], true])

      Rake::Task['repositories:fetch_dependencies_for_github_actions_tags'].execute

      assert_requested query, times: 2
      assert_equal [repo.tags.sole.id], ParseTagDependenciesWorker.jobs.sole['args']
    end
  end

  test 'an entirely fresh Actions batch still schedules outstanding parses' do
    repo = project(tags_last_synced_at: 1.hour.ago)
    tag = create(:tag, repository: repo)
    Repository.stubs(:github_actions_package_names).returns([repo.full_name])
    CronLock.expects(:acquire).yields

    Rake::Task['repositories:fetch_dependencies_for_github_actions_tags'].execute

    assert_not_requested :post, @endpoint
    assert_equal [tag.id], ParseTagDependenciesWorker.jobs.sole['args']
  end

  test 'a rate limited Actions batch still parses stored tags without individual requests' do
    repos = [project, project]
    tag = create(:tag, repository: repos.first)
    Repository.stubs(:github_actions_package_names).returns(repos.map(&:full_name))
    CronLock.expects(:acquire).yields
    query = stub_request(:post, @endpoint).to_return(headers: @json, body: { errors: [{ type: 'RATE_LIMITED' }] }.to_json)

    Rake::Task['repositories:fetch_dependencies_for_github_actions_tags'].execute

    assert_requested query, times: 1
    assert_equal [tag.id], ParseTagDependenciesWorker.jobs.sole['args']
    assert_nil repos.first.reload.tags_last_synced_at
  end

  test 'a throttled continuation stops Actions refreshes but still parses stored tags across batches' do
    repos = Array.new(11) { |i| project(full_name: "org/action#{i}", owner: 'org') }
    tags = [repos.first, repos.last].map { |repo| create(:tag, repository: repo) }
    Repository.stubs(:github_actions_package_names).returns(repos.map(&:full_name))
    CronLock.expects(:acquire).yields
    data = repos.to_h { |repo| ["r#{repo.id}", page('v1', more: true)] }
    query = stub_request(:post, @endpoint).to_return(headers: @json, body: { data: data }.to_json)
      .then.to_return(headers: @json, body: { errors: [{ type: 'RATE_LIMITED' }] }.to_json)

    Rake::Task['repositories:fetch_dependencies_for_github_actions_tags'].execute

    assert_requested query, times: 2
    assert_equal tags.map(&:id).sort, ParseTagDependenciesWorker.jobs.map { |job| job['args'].sole }.sort
    assert_nil repos.first.reload.tags_last_synced_at
  end

  test 'a missing Actions repository does not prevent importing the other aliases' do
    good = project
    missing = project
    Repository.stubs(:github_actions_package_names).returns([good.full_name, missing.full_name])
    CronLock.expects(:acquire).yields
    data = { "r#{good.id}" => page, "r#{missing.id}" => nil }
    errors = [{ type: 'NOT_FOUND', path: ["r#{missing.id}"] }]
    query = stub_request(:post, @endpoint).to_return(headers: @json, body: { data: data, errors: errors }.to_json)

    Rake::Task['repositories:fetch_dependencies_for_github_actions_tags'].execute

    assert_requested query, times: 1
    assert good.reload.tags_last_synced_at
    assert_nil missing.reload.tags_last_synced_at
  end

  test 'overdue tag checks progress even when both metadata queues are paused' do
    critical = Array.new(11) { project(tags_last_synced_at: 2.days.ago) }
    fresh = project(tags_last_synced_at: 1.hour.ago)
    weekly = project(tags_last_synced_at: 2.days.ago)
    private_repo = project(private: true)
    removed = project(status: 'Removed')
    other = %i[gitlab_host gitea_host forgejo_host bitbucket_host].map do |kind|
      project(host: create(kind), tags_last_synced_at: 8.days.ago)
    end
    unsupported = project(host: create(:sourcehut_host))
    Sidekiq::Queue.stubs(:new).returns(stub(latency: 600))
    Sidekiq::Queue.stubs(:new).with('tags').returns(stub(latency: 0))
    CronLock.expects(:acquire).yields
    ClickhouseClient.stubs(:from_env).returns(stub)
    { 'critical' => critical + [fresh, private_repo, removed], 'interesting' => other + [weekly, unsupported] }.each do |group, repos|
      key = "repositories:importance_tags:#{group}"
      REDIS.expects(:get).with(key).returns('123')
      RepositoryImportance.expects(:sync_ids).with(group, has_entries(cursor: 123)).returns(repos.map(&:id))
      REDIS.expects(:set).with(key, 0)
    end

    Rake::Task['repositories:sync_important'].execute

    assert_equal critical.map(&:id).each_slice(10).map { |ids| [ids, 'critical'] }, DownloadGithubTagsWorker.jobs.pluck('args')
    assert_equal other.map(&:id).sort, DownloadTagsWorker.jobs.pluck('args').map(&:first).sort
    other.first.update_column(:tags_last_synced_at, Time.current)
    other.last.update_column(:private, true)
    other[1, 2].each do |repo|
      REDIS.stubs(:get).with("#{repo.host.kind}_token:#{repo.host_id}").returns(nil)
      stub_request(:get, "#{repo.host.url}/api/v1/repos/#{repo.full_name}/tags")
        .to_return(headers: @json, body: [{ name: 'v1', commit: { sha: 'abc', created: '2026-01-01' } }].to_json)
    end
    DownloadTagsWorker.drain
    assert_equal [0, 1, 1, 0], other.map { |repo| repo.tags.count }
  end

  test 'one request covers due GitHub projects and pagination stays with the correct repository' do
    repo = project
    empty = project(fork: true)
    fresh = project(tags_last_synced_at: 1.minute.ago)
    hidden = project(private: true)
    pages = { "r#{repo.id}" => page('v2', more: true), "r#{empty.id}" => page }
    first = stub_request(:post, @endpoint).with do |request|
      query = JSON.parse(request.body)['query']
      query.include?("r#{repo.id}: repository") && query.include?("r#{empty.id}: repository") &&
        query.scan('repository(').size == 2
    end.to_return(headers: @json, body: { data: pages }.to_json)
    second = stub_request(:post, @endpoint).with do |request|
      query = JSON.parse(request.body)['query']
      query.include?('after: "cursor"') && query.include?(repo.project_name) && !query.include?(empty.project_name)
    end.to_return(headers: @json, body: { data: { repository: page('v1') } }.to_json)
    stub_request(:get, "https://api.github.com/repos/#{repo.full_name}/releases")
      .with(query: { per_page: '100' }).to_return(headers: @json, body: '[]')

    DownloadGithubTagsWorker.new.perform([repo.id, empty.id, fresh.id, hidden.id], 'critical')

    assert_requested first, times: 1
    assert_requested second, times: 1
    assert_equal %w[v1 v2], repo.tags.order(:name).pluck(:name)
    assert_equal 2, repo.reload.tags_count
    assert empty.reload.tags_last_synced_at
    assert_empty empty.tags
    assert_nil hidden.reload.tags_last_synced_at
  end

  test 'an error on one alias preserves its data and retries only that repository' do
    good = project
    bad = project
    old = create(:tag, repository: bad, name: 'old', sha: 'abc')
    pages = { "r#{good.id}" => page, "r#{bad.id}" => page('partial') }
    errors = [{ path: ["r#{bad.id}", 'refs'], message: 'unavailable' }]
    stub_request(:post, @endpoint).to_return(headers: @json, body: { data: pages, errors: errors }.to_json)

    DownloadGithubTagsWorker.new.perform([good.id, bad.id], 'critical')

    assert good.reload.tags_last_synced_at
    assert_nil bad.reload.tags_last_synced_at
    assert_equal [old.id], bad.tags.pluck(:id)
    assert_equal [[bad.id, 'critical']], DownloadTagsWorker.jobs.pluck('args')
  end

  [502, 503, 504].each do |status|
    test "HTTP #{status} falls back to individual checks without marking the batch fresh" do
      ids = [project.id, project.id]
      stub_request(:post, @endpoint).to_return(status: status)

      DownloadGithubTagsWorker.new.perform(ids, 'interesting')

      assert_equal ids.sort, DownloadTagsWorker.jobs.pluck('args').map(&:first).sort
      assert_equal [nil, nil], Repository.where(id: ids).pluck(:tags_last_synced_at)
    end
  end

  test 'a rate limit on page two leaves the repository due for the retry' do
    repo = project(tags_last_synced_at: 2.days.ago)
    previous = repo.reload.tags_last_synced_at
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil).then.raises(GithubRateLimitUnavailable.new(60)).then.returns(nil)
    first = { data: { "r#{repo.id}" => page('v2', more: true) } }
    last = { data: { repository: page('v1') } }
    stub_request(:post, @endpoint).to_return(*[first, first, last].map { |body| { headers: @json, body: body.to_json } })
    Hosts::Github.any_instance.stubs(:fetch_releases).returns([[], true])

    worker = DownloadGithubTagsWorker.new
    assert_raises(GithubRateLimitUnavailable) { worker.perform([repo.id], 'critical') }
    assert_equal previous, repo.reload.tags_last_synced_at
    worker.perform([repo.id], 'critical')
    assert_equal %w[v1 v2], repo.tags.order(:name).pluck(:name)
  end

  test 'an individual retry after a failed release request still runs' do
    repo = project
    create(:release, repository: repo, uuid: '1', tag_name: 'v1')
    stub_request(:post, @endpoint).to_return(headers: @json, body: { data: { repository: page('v1') } }.to_json)
    releases = stub_request(:get, "https://api.github.com/repos/#{repo.full_name}/releases")
      .with(query: { per_page: '100' }).to_return(status: 503).then.to_return(headers: @json, body: '[]')

    worker = DownloadTagsWorker.new
    assert_raises(Octokit::ServiceUnavailable) { worker.perform(repo.id, 'interesting') }
    assert_nil repo.reload.tags_last_synced_at
    worker.perform(repo.id, 'interesting')
    assert_requested releases, times: 2
    assert_empty repo.releases.reload
    assert repo.reload.tags_last_synced_at
  end

  test 'a failed request does not undo a concurrent tag check' do
    repo = project
    newer = Time.current.change(usec: 0) + 2.seconds
    stub_request(:post, @endpoint).to_return do
      repo.update_column(:tags_last_synced_at, newer)
      { status: 503 }
    end

    assert_raises(Octokit::ServiceUnavailable) { DownloadTagsWorker.new.perform(repo.id, 'critical') }
    assert_equal newer, repo.reload.tags_last_synced_at
  end

  test 'a tag refresh between queued imports only satisfies the earlier event' do
    enabled = SidekiqUniqueJobs.config.enabled
    SidekiqUniqueJobs.config.enabled = true
    repo = project(tags_last_synced_at: 1.minute.ago)
    data = { "r#{repo.id}" => page('v2') }
    query = stub_request(:post, @endpoint).to_return(headers: @json, body: { data: data }.to_json)
    DownloadGithubTagsWorker.perform_async([repo.id], nil, 2.minutes.ago.iso8601(6))
    DownloadGithubTagsWorker.perform_async([repo.id], nil, Time.current.iso8601(6))

    DownloadGithubTagsWorker.drain

    assert_requested query, times: 1
    assert_equal ['v2'], repo.tags.pluck(:name)
  ensure
    SidekiqUniqueJobs.config.enabled = enabled
  end

  test 'a GraphQL rate limit retries the batch without individual jobs' do
    repos = [project, project]
    query = stub_request(:post, @endpoint).to_return(headers: @json, body: { errors: [{ type: 'RATE_LIMITED' }] }.to_json)

    assert_raises(GithubRateLimitUnavailable) { DownloadGithubTagsWorker.new.perform(repos.map(&:id)) }

    assert_requested query, times: 1
    assert_empty DownloadTagsWorker.jobs
    assert repos.none? { |repo| repo.reload.tags_last_synced_at }
  end

  test 'a throttle anywhere in a mixed response takes priority over individual fallbacks' do
    repos = [project, project]
    errors = [{ type: 'NOT_FOUND' }, { type: 'RATE_LIMITED', path: ["r#{repos.last.id}"] }]
    stub_request(:post, @endpoint).to_return(headers: @json, body: { errors: errors }.to_json)

    assert_raises(GithubRateLimitUnavailable) { DownloadGithubTagsWorker.new.perform(repos.map(&:id)) }
    assert_empty DownloadTagsWorker.jobs
  end

  test 'a throttled importance release request without Retry-After uses the default delay' do
    repo = project
    data = { "r#{repo.id}" => page.merge(releases: { totalCount: 1 }) }
    stub_request(:post, @endpoint).to_return(headers: @json, body: { data: data }.to_json)
    stub_request(:get, "https://api.github.com/repos/#{repo.full_name}/releases")
      .with(query: { per_page: '100' }).to_return(status: 429)

    error = assert_raises(GithubRateLimitUnavailable) { DownloadGithubTagsWorker.new.perform([repo.id], 'critical') }
    assert_equal 60, error.retry_after
    assert_nil repo.reload.tags_last_synced_at
    assert_empty DownloadTagsWorker.jobs
  end

  test 'a secondary limit on the initial query defers the whole importance batch' do
    repos = [project, project]
    stub_request(:post, @endpoint).to_return(status: 403, headers: @json.merge('Retry-After' => '90'),
      body: { message: 'You have exceeded a secondary rate limit.' }.to_json)

    error = assert_raises(GithubRateLimitUnavailable) { DownloadGithubTagsWorker.new.perform(repos.map(&:id), 'critical') }
    assert_equal 90, error.retry_after
    assert_empty DownloadTagsWorker.jobs
  end

  test 'a throttled continuation leaves the event batch due and skips the release request' do
    repo = project
    data = { "r#{repo.id}" => page('v1', more: true) }
    stub_request(:post, @endpoint).to_return(headers: @json, body: { data: data }.to_json)
      .then.to_return(headers: @json, body: { errors: [{ type: 'RATE_LIMITED' }] }.to_json)

    assert_raises(GithubRateLimitUnavailable) { DownloadGithubTagsWorker.new.perform([repo.id]) }
    assert_nil repo.reload.tags_last_synced_at
    assert_empty DownloadTagsWorker.jobs
  end

  test 'a throttled release request respects retry-after without splitting an event batch' do
    repo = project
    data = { "r#{repo.id}" => page.merge(releases: { totalCount: 1 }) }
    stub_request(:post, @endpoint).to_return(headers: @json, body: { data: data }.to_json)
    stub_request(:get, "https://api.github.com/repos/#{repo.full_name}/releases")
      .with(query: { per_page: '100' }).to_return(status: 429, headers: { 'Retry-After' => '123' })

    error = assert_raises(GithubRateLimitUnavailable) { DownloadGithubTagsWorker.new.perform([repo.id]) }
    assert_equal 123, error.retry_after
    assert_nil repo.reload.tags_last_synced_at
    assert_empty DownloadTagsWorker.jobs
  end

  test 'a failed event query falls back to individual checks without an importance group' do
    ids = [project.id, project.id]
    stub_request(:post, @endpoint).to_return(status: 503)
    DownloadGithubTagsWorker.new.perform(ids, nil, Time.current.iso8601(6))
    assert_equal ids.sort, DownloadTagsWorker.jobs.map { |job| job['args'].sole }.sort
  end

  test 'a release failure queues only that repository and leaves the rest of the event batch running' do
    repos = Array.new(3) { |i| project(full_name: "org/project#{i}", owner: 'org') }
    data = repos.to_h { |repo| ["r#{repo.id}", page.merge(releases: { totalCount: 1 })] }
    stub_request(:post, @endpoint).to_return(headers: @json, body: { data: data }.to_json)
    repos.each_with_index do |repo, i|
      stub_request(:get, "https://api.github.com/repos/#{repo.full_name}/releases")
        .with(query: { per_page: '100' }).to_return(status: i == 1 ? 503 : 200, headers: @json, body: '[]')
    end

    DownloadGithubTagsWorker.new.perform(repos.map(&:id), nil, 1.minute.ago.iso8601(6))

    assert_equal [true, false, true], repos.map { |repo| repo.reload.tags_last_synced_at.present? }
    assert_equal [[repos.second.id]], DownloadTagsWorker.jobs.pluck('args')
  end

  test 'empty and HTML GitHub responses leave tag checks due without splitting the batch' do
    repo = project
    stub_request(:post, @endpoint).to_return(body: '').then.to_return(body: '<!DOCTYPE html><html>Bad gateway</html>')
    Appsignal.expects(:increment_counter).with('github_tags_upstream_error', 1, reason: 'empty').once
    Appsignal.expects(:increment_counter).with('github_tags_upstream_error', 1, reason: 'html').once
    assert_raises(Hosts::Github::InvalidTagResponse) { DownloadGithubTagsWorker.new.perform([repo.id]) }
    assert_raises(Hosts::Github::InvalidTagResponse) { DownloadTagsWorker.new.perform(repo.id) }
    assert_nil repo.reload.tags_last_synced_at
    assert_empty DownloadTagsWorker.jobs
  end

  test 'malformed JSON from the tag query still surfaces' do
    repo = project
    stub_request(:post, @endpoint).to_return(body: '{"data":')
    assert_raises(JSON::ParserError) { DownloadTagsWorker.new.perform(repo.id) }
  end

  test 'individual release downloads defer on GitHub rate limits' do
    repo = project
    data = { repository: page.merge(releases: { totalCount: 1 }) }
    stub_request(:post, @endpoint).to_return(headers: @json, body: { data: data }.to_json)
    stub_request(:get, "https://api.github.com/repos/#{repo.full_name}/releases")
      .with(query: { per_page: '100' }).to_return(status: 429, headers: { 'Retry-After' => '87' })
    Appsignal.expects(:increment_counter).with('github_tags_upstream_error', 1, reason: 'rate_limited').once
    error = assert_raises(GithubRateLimitUnavailable) { DownloadTagsWorker.new.perform(repo.id) }
    assert_equal 87, error.retry_after
    assert_nil repo.reload.tags_last_synced_at
  end

  def project(**attrs)
    create(:repository, host: @github, private: false, last_synced_at: Time.current, **attrs)
  end

  def page(name = nil, more: false)
    nodes = name ? [{ name: name, target: { __typename: 'Commit', oid: name, committer: { date: '2026-01-01' } } }] : []
    { refs: { nodes: nodes, pageInfo: { hasNextPage: more, endCursor: 'cursor' } }, releases: { totalCount: 0 } }
  end
end
