require 'test_helper'

class PingOwnerWorkerTest < ActiveSupport::TestCase
  setup do
    @unique_jobs_enabled = SidekiqUniqueJobs.config.enabled
    SidekiqUniqueJobs.config.enabled = false
    @host = create(:github_host)
    [SyncOwnerWorker, SyncRepositoryWorker].each(&:clear)
  end

  teardown do
    [SyncOwnerWorker, SyncRepositoryWorker].each(&:clear)
    SidekiqUniqueJobs.config.enabled = @unique_jobs_enabled
  end

  test 'pings skip fresh owners and still queue stale and unknown owners' do
    create(:owner, host: @host, login: 'Fresh', last_synced_at: 6.days.ago)
    create(:owner, host: @host, login: 'Stale', last_synced_at: 8.days.ago)

    %w[fresh stale Unknown].each { |login| PingOwnerWorker.new.perform(@host.name, login) }

    assert_equal [[@host.id, 'Stale'], [@host.id, 'Unknown']], SyncOwnerWorker.jobs.pluck('args')
  end

  test 'a queued mixed-case login skips the crawl if the owner has since synced' do
    owner = create(:owner, host: @host, login: 'Alice', last_synced_at: nil)
    PingOwnerWorker.new.perform(@host.name, 'alice')
    assert_equal [[@host.id, 'Alice']], SyncOwnerWorker.jobs.pluck('args')

    owner.update_column(:last_synced_at, Time.current)
    Hosts::Github.any_instance.expects(:fetch_owner).never
    SyncOwnerWorker.drain
  end

  test 'GitHub owner crawls skip known and unknown forks across pages' do
    create(:owner, host: @host, login: 'Alice', last_synced_at: 8.days.ago)
    create(:repository, host: @host, full_name: 'alice/known', fork: true, last_synced_at: 8.days.ago)
    Hosts::Github.any_instance.stubs(:fetch_owner).returns(login: 'Alice', uuid: '123')
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil)
    url = 'https://api.github.com/users/Alice/repos'
    headers = { 'Content-Type' => 'application/json' }
    stub_request(:get, url).with(query: { type: 'all', per_page: '100' }).to_return(
      headers: headers.merge('Link' => %(<#{url}?page=2>; rel="next")),
      body: [{ full_name: 'Alice/Known', fork: true }, { full_name: 'Alice/New', fork: false }].to_json)
    stub_request(:get, "#{url}?page=2").to_return(headers: headers,
      body: [{ full_name: 'Alice/Fork', fork: true }, { full_name: 'Alice/Other', fork: false }].to_json)

    SyncOwnerWorker.new.perform(@host.id, 'Alice')

    assert_equal %w[Alice/New Alice/Other].map { |name| [@host.id, name] }, SyncRepositoryWorker.jobs.pluck('args')
  end

  test 'owner crawls queue only stale, never synced and missing repositories on this host' do
    create(:owner, host: @host, login: 'Alice', last_synced_at: 8.days.ago)
    create(:repository, host: @host, full_name: 'alice/fresh', last_synced_at: 6.days.ago)
    create(:repository, host: @host, full_name: 'alice/stale', last_synced_at: 8.days.ago)
    create(:repository, host: @host, full_name: 'alice/never', last_synced_at: nil)
    create(:repository, host: create(:gitlab_host), full_name: 'alice/new', last_synced_at: Time.current)
    Hosts::Github.any_instance.expects(:fetch_owner).with('Alice').returns(login: 'Alice', uuid: '123')
    Hosts::Github.any_instance.expects(:load_owner_repos_names).returns(%w[Alice/Fresh Alice/Stale Alice/Never Alice/New])

    SyncOwnerWorker.new.perform(@host.id, 'Alice')

    assert_equal %w[Alice/Stale Alice/Never Alice/New].map { |name| [@host.id, name] }, SyncRepositoryWorker.jobs.pluck('args')
  end

  def listed_repos(token: 'test-token')
    create(:owner, host: @host, login: 'Alice', uuid: '123', last_synced_at: 8.days.ago)
    Hosts::Github.any_instance.stubs(:fetch_owner).returns(login: 'Alice', uuid: '123')
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(token)
    Array.new(5) do |i|
      repo = create(:repository, host: @host, full_name: "Alice/project#{i}", owner: 'Alice', uuid: (100+i).to_s,
                    last_synced_at: 8.days.ago, tags_count: 3, private: false, scm: 'git', subscribers_count: 2,
                    pull_requests_enabled: true, template: false, stargazers_count: 4, default_branch: 'main',
                    created_at: 2.years.ago.change(usec: 0), updated_at: 1.month.ago.change(usec: 0))
      { full_name: repo.full_name, id: repo.uuid.to_i, node_id: "node#{i}", private: false, fork: false,
        owner: { login: 'Alice' }, created_at: repo.created_at.iso8601, updated_at: repo.updated_at.iso8601,
        is_template: false, stargazers_count: 4, default_branch: 'main', archived: false, topics: [],
        license: nil, description: nil, mirror_url: nil, homepage: nil, size: nil, language: nil, has_issues: nil,
        forks_count: nil, open_issues_count: nil, pushed_at: nil }
    end
  end

  def stub_listing(items)
    stub_request(:get, 'https://api.github.com/users/Alice/repos').with(query: { type: 'all', per_page: '100' })
      .to_return(headers: { 'Content-Type' => 'application/json' }, body: items.to_json)
  end

  def listing_nodes(items)
    items.map do |item|
      { databaseId: item[:id], nameWithOwner: item[:full_name], isPrivate: false, isFork: false,
        templateRepository: nil, watchers: { totalCount: 2 } }
    end
  end

  test 'only unchanged public listings with matching subscriber counts skip individual sync' do
    items = listed_repos
    items[3][:stargazers_count] = 5
    items[4].delete(:topics)
    stub_listing(items)
    nodes = listing_nodes(items.first(3))
    nodes[1][:watchers][:totalCount] = 3
    nodes[2] = nil
    request = stub_request(:post, 'https://api.github.com/graphql')
      .with { |req| JSON.parse(req.body).dig('variables', 'ids').sort == %w[node0 node1 node2] }
      .to_return(headers: { 'Content-Type' => 'application/json' }, body: { data: { nodes: nodes } }.to_json)
    SyncOwnerWorker.new.perform(@host.id, 'Alice')
    assert_requested request, times: 1
    assert_equal items.drop(1).map { |item| [@host.id, item[:full_name]] }, SyncRepositoryWorker.jobs.pluck('args')
    assert_equal ['Alice/project0'], @host.repositories.where('last_synced_at > ?', 1.day.ago).pluck(:full_name)
  end

  test 'a failed subscriber query leaves every listing queued for normal sync' do
    items = listed_repos
    stub_listing(items)
    stub_request(:post, 'https://api.github.com/graphql').to_return(status: 502)
    SyncOwnerWorker.new.perform(@host.id, 'Alice')
    assert_equal items.map { |item| [@host.id, item[:full_name]] }, SyncRepositoryWorker.jobs.pluck('args')
    assert_empty @host.repositories.where('last_synced_at > ?', 1.day.ago)
  end

  test 'private, forked, transferred and template changes need individual checks' do
    items = listed_repos
    items[0][:private] = true
    items[1][:owner][:login] = 'Bob'
    stub_listing(items)
    nodes = listing_nodes(items.drop(2))
    nodes[0][:isPrivate] = true
    nodes[1][:isFork] = true
    nodes[2][:templateRepository] = { nameWithOwner: 'Bob/starter' }
    stub_request(:post, 'https://api.github.com/graphql')
      .with { |req| JSON.parse(req.body).dig('variables', 'ids').sort == %w[node2 node3 node4] }
      .to_return(headers: { 'Content-Type' => 'application/json' }, body: { data: { nodes: nodes } }.to_json)
    SyncOwnerWorker.new.perform(@host.id, 'Alice')
    assert_equal 5, SyncRepositoryWorker.jobs.size
    assert_empty @host.repositories.where('last_synced_at > ?', 1.day.ago)
  end

  test 'partial GraphQL errors leave the batch for individual sync' do
    items = listed_repos
    stub_listing(items)
    nodes = listing_nodes(items)
    nodes[0] = nil
    body = { data: { nodes: nodes }, errors: [{ message: 'Unavailable' }] }
    stub_request(:post, 'https://api.github.com/graphql')
      .to_return(headers: { 'Content-Type' => 'application/json' }, body: body.to_json)
    SyncOwnerWorker.new.perform(@host.id, 'Alice')
    assert_equal 5, SyncRepositoryWorker.jobs.size
  end

  test 'without credentials the listing adds no GraphQL request' do
    stub_listing(listed_repos(token: nil))
    SyncOwnerWorker.new.perform(@host.id, 'Alice')
    assert_not_requested :post, 'https://api.github.com/graphql'
    assert_equal 5, SyncRepositoryWorker.jobs.size
  end

  test 'GitLab still enqueues stale repositories by name' do
    host = create(:gitlab_host)
    owner = create(:owner, host: host, login: 'Alice')
    Hosts::Gitlab.any_instance.expects(:load_owner_repos_names).with(owner).returns(['Alice/project'])
    owner.sync_repositories
    assert_equal [[host.id, 'Alice/project']], SyncRepositoryWorker.jobs.pluck('args')
  end

  test 'only matching validators follow the listing timestamp and concurrent refreshes win' do
    previous = ENV.to_h.slice('GITHUB_REPOSITORY_ETAGS_ENABLED', 'MEMCACHE_SERVERS')
    ENV['GITHUB_REPOSITORY_ETAGS_ENABLED'] = 'true'
    ENV['MEMCACHE_SERVERS'] = 'localhost:11211'
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    items = listed_repos
    stub_listing(items)
    first, second, third = @host.repositories.order(:uuid).first(3)
    validator = { etag: '"abc"', token_key: GithubTokenPool.new.token_pause_key('test-token') }
    [first, second, third].each do |repo|
      stamp = repo == second ? 1.year.ago : repo.last_synced_at
      Rails.cache.write(GithubRepositoryEtag.key(repo), validator.merge(synced_at: stamp.iso8601(6)))
    end
    concurrent = 1.hour.ago.change(usec: 0)
    stub_request(:post, 'https://api.github.com/graphql').to_return do
      third.update_column(:last_synced_at, concurrent)
      { headers: { 'Content-Type' => 'application/json' }, body: { data: { nodes: listing_nodes(items) } }.to_json }
    end
    SyncOwnerWorker.new.perform(@host.id, 'Alice')
    assert_equal concurrent, third.reload.last_synced_at
    assert_equal [[@host.id, third.full_name]], SyncRepositoryWorker.jobs.pluck('args')
    assert_equal validator.merge(synced_at: first.reload.last_synced_at.iso8601(6)), GithubRepositoryEtag.new(first).read
    assert_nil GithubRepositoryEtag.new(second.reload).read
    assert_nil GithubRepositoryEtag.new(third).read
  ensure
    %w[GITHUB_REPOSITORY_ETAGS_ENABLED MEMCACHE_SERVERS].each { |key| ENV[key] = previous[key] }
  end
end
