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
end
