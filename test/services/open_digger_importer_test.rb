require 'test_helper'

class OpenDiggerImporterTest < ActiveSupport::TestCase
  setup do
    @host = create(:github_host)
    @importer = OpenDiggerImporter.new(Time.utc(2026, 12, 30, 6))
    @key = 'opendigger:imported:2026-12-30-6.json.gz'
    @url = 'https://gharchive.open-digger.net/2026-12-30-6.json.gz'
    @enabled = SidekiqUniqueJobs.config.enabled
    SidekiqUniqueJobs.config.enabled = false
    [PingWorker, SyncRepositoryWorker, UpdateRepositoryWorker, SyncOwnerWorker, DownloadGithubTagsWorker, DownloadTagsWorker].each(&:clear)
  end

  teardown do
    [PingWorker, SyncRepositoryWorker, UpdateRepositoryWorker, SyncOwnerWorker, DownloadGithubTagsWorker, DownloadTagsWorker].each(&:clear)
    SidekiqUniqueJobs.config.enabled = @enabled
  end

  test 'spreads tag batches without delaying pings or changing the event cutoff' do
    repos = Array.new(21) { |i| create(:repository, host: @host, full_name: "org/repo#{i}", last_synced_at: nil) }
    events = repos.map { |repo| event('ReleaseEvent', repo.full_name) }
    stub_request(:get, @url).to_return(body: archive(events))

    freeze_time do
      stats = @importer.process(enqueue: true)
      assert_equal [3, 21], stats.values_at(:tags_enqueued, :pings_enqueued)
      assert PingWorker.jobs.none? { |job| job['at'] }
      jobs = DownloadGithubTagsWorker.jobs
      assert_equal [0, 3, 6], jobs.map { |job| job.fetch('at') - Time.now.to_f }
      assert_equal [Time.current.iso8601(6)], jobs.map { |job| job['args'].last }.uniq
      assert_equal repos.map(&:id), jobs.flat_map { |job| job['args'].first }
    end
  end

  test 'event batches import fresh repositories and retry only the failed alias' do
    repos = Array.new(11) do |i|
      create(:repository, host: @host, owner: 'org', full_name: "org/repo#{i}",
             last_synced_at: Time.current, tags_last_synced_at: Time.current)
    end
    events = repos.map { |repo| event('CreateEvent', repo.full_name, 'tag') }
    events << event('ReleaseEvent', repos.first.full_name)
    stub_request(:get, @url).to_return(body: archive(events))
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil)
    node = { name: 'v1', target: { __typename: 'Commit', oid: 'abc', committer: { date: '2026-01-01' } } }
    page = { refs: { nodes: [node], pageInfo: { hasNextPage: false } }, releases: { totalCount: 0 } }
    sizes = []
    stub_request(:post, 'https://api.github.com/graphql').to_return do |request|
      ids = JSON.parse(request.body)['query'].scan(/r(\d+): repository/).flatten.map(&:to_i)
      sizes << ids.size
      data = ids.to_h { |id| ["r#{id}", id == repos.first.id ? nil : page] }
      { headers: { 'Content-Type' => 'application/json' }, body: { data: data }.to_json }
    end

    assert_equal 2, @importer.preview[:tag_jobs]
    assert_empty DownloadGithubTagsWorker.jobs
    assert_equal 2, @importer.process(enqueue: true)[:tags_enqueued]
    DownloadGithubTagsWorker.drain

    assert_equal [10, 1], sizes
    assert_equal repos.drop(1).map(&:id).sort, Tag.where(repository: repos).pluck(:repository_id).sort
    assert_equal [[repos.first.id]], DownloadTagsWorker.jobs.pluck('args')
    assert_empty PingWorker.jobs
  end

  test 'overlapping event imports and retries skip completed checks but a later event still runs' do
    repos = Array.new(3) { |i| create(:repository, host: @host, full_name: "org/project#{i}") }
    events = repos.map { |repo| event('ReleaseEvent', repo.full_name).deep_stringify_keys }
    github = GithubEventImporter.new(@host, source: :gharchive)
    github.process(events.first(2), enqueue: true)
    stub_request(:get, @url).to_return(body: archive(events.last(2)))
    @importer.process(enqueue: true)
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil)
    checks = []
    stub_request(:post, 'https://api.github.com/graphql').to_return do |request|
      ids = JSON.parse(request.body)['query'].scan(/r(\d+): repository/).flatten.map(&:to_i)
      checks << ids.sort
      page = { refs: { nodes: [], pageInfo: { hasNextPage: false } }, releases: { totalCount: 0 } }
      data = ids.to_h { |id| ["r#{id}", page] }
      { headers: { 'Content-Type' => 'application/json' }, body: { data: data }.to_json }
    end

    first_args = DownloadGithubTagsWorker.jobs.first.fetch('args')
    DownloadGithubTagsWorker.drain
    DownloadGithubTagsWorker.new.perform(*first_args)
    travel 1.minute do
      github.process([events.second], enqueue: true)
      DownloadGithubTagsWorker.drain
    end

    assert_equal [repos.first(2).map(&:id), [repos.last.id], [repos.second.id]], checks
  end

  test 'tag creation and release events share a check for a recently synced repository' do
    repo = create(:repository, host: @host, full_name: 'owner/repo', last_synced_at: Time.current)
    events = [event('CreateEvent', 'owner/repo', 'tag'), event('ReleaseEvent', 'owner/repo'),
              event('CreateEvent', 'owner/other', 'tag')]
    stub_request(:get, @url).to_return(body: archive(events))

    stats = @importer.process(enqueue: true)
    assert_equal [2, 1, 1], stats.values_at(:repositories_processed, :repositories_with_releases, :tag_jobs)
    assert_equal [['tags', [repo.id]]], DownloadGithubTagsWorker.jobs.map { |job| [job['queue'], job['args'].first] }
  end

  test 'previews and imports every eligible repository across batches' do
    recent = create(:repository, host: @host, full_name: 'Owner/Recent', tags_last_synced_at: 1.minute.ago, last_synced_at: 1.day.ago)
    events = [
      event('PushEvent', 'owner/reused'),
      event('PublicEvent', 'Owner/Reused'),
      event('CreateEvent', 'owner/new', 'repository'),
      event('CreateEvent', 'owner/branch', 'branch'),
      event('PublicEvent', 'owner/recent'),
      event('ReleaseEvent', 'owner/Recent'),
      event('PublicEvent', 'owner/bad/path')
    ]
    events.concat(1_100.times.map { |i| event('PushEvent', "owner/active#{i}") })
    stub_request(:get, @url).to_return(body: archive(events))
    REDIS.expects(:exists?).with(@key).returns(false, true).twice
    REDIS.expects(:set).with(@key, '1', ex: 7.days.to_i).once

    preview = @importer.preview
    assert_equal [1_103, 1, 1_102, 1], preview.values_at(:repositories_processed, :recent, :ping_jobs, :tag_jobs)
    assert_equal 1_102, preview[:unknown]
    assert_empty PingWorker.jobs
    assert_empty DownloadGithubTagsWorker.jobs
    assert_equal preview.merge(pings_enqueued: 1_102, tags_enqueued: 1), @importer.import
    assert @importer.import[:skipped]
    assert_equal ['ping'], PingWorker.jobs.pluck('queue').uniq
    names = PingWorker.jobs.map { |job| job['args'][1] }
    assert_equal ['owner/reused', 'owner/new'], names.take(2)
    assert_equal 1_100, names.grep(%r{\Aowner/active}).uniq.size
    assert_equal [['tags', [recent.id]]], DownloadGithubTagsWorker.jobs.map { |job| [job['queue'], job['args'].first] }
    assert_empty Import.all
  end

  test 'distinguishes stale, removed and unknown releases from recent pushes' do
    old = create(:repository, host: @host, full_name: 'Owner/Old', last_synced_at: 8.days.ago)
    create(:repository, host: @host, full_name: 'Owner/Recent', last_synced_at: 1.hour.ago)
    create(:repository, host: @host, full_name: 'Owner/Gone', status: 'Removed', last_synced_at: 1.hour.ago)
    events = [event('ReleaseEvent', 'owner/old'), event('PushEvent', 'owner/recent'),
              event('ReleaseEvent', 'owner/gone'), event('ReleaseEvent', 'owner/new')]
    stub_request(:get, @url).to_return(body: archive(events))
    REDIS.stubs(:exists?).with(@key).returns(false)
    REDIS.stubs(:set).with(@key, '1', ex: 7.days.to_i)

    stats = @importer.import
    assert_equal [1, 1, 1, 1], stats.values_at(:recent, :stale, :removed, :unknown)
    assert_equal %w[owner/old owner/gone owner/new], PingWorker.jobs.map { |job| job['args'][1] }
    assert_equal [old.id], DownloadGithubTagsWorker.jobs.sole['args'].first
  end

  test 'refreshes known forks but only creates a new fork on an independent ping' do
    create(:owner, host: @host, login: 'owner')
    known = create(:repository, host: @host, full_name: 'owner/known', fork: true, last_synced_at: 8.days.ago)
    events = [event('PushEvent', known.full_name), event('PublicEvent', 'owner/fork'), event('PublicEvent', 'owner/source')]
    stub_request(:get, @url).to_return(body: archive(events))
    REDIS.stubs(:exists?).with(@key).returns(false)
    REDIS.stubs(:set).with(@key, '1', ex: 7.days.to_i)
    attributes = { owner: 'owner', created_at: 1.day.ago, updated_at: 1.hour.ago, fork: true, uuid: '123', full_name: 'owner/fork' }
    Hosts::Github.any_instance.stubs(:fetch_repository).with('owner/fork').returns(attributes)
    Hosts::Github.any_instance.stubs(:fetch_repository).with('owner/source')
      .returns(attributes.merge(fork: false, uuid: '456', full_name: 'owner/source'))

    @importer.import
    PingWorker.drain
    SyncRepositoryWorker.drain

    assert_empty SyncOwnerWorker.jobs
    assert_equal [[known.id, false]], UpdateRepositoryWorker.jobs.pluck('args')
    assert_nil @host.find_repository('owner/fork')
    assert @host.find_repository('owner/source')

    PingWorker.new.perform(@host.name, 'owner/fork', false)
    SyncRepositoryWorker.drain
    assert @host.find_repository('owner/fork').fork?
  end

  test 'skips repeat discoveries of a rejected fork until it expires or the name is reused' do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    attributes = { full_name: 'Owner/Fork', uuid: 123, created_at: 1.day.ago, fork: true }
    Hosts::Github.any_instance.expects(:fetch_repository).once.returns(attributes)
    SyncRepositoryWorker.new.perform(@host.id, 'owner/fork', 'opendigger')
    push = event('PushEvent', 'owner/fork')
    push[:repo][:id] = 123
    stub_request(:get, @url).to_return(body: archive([push]))

    assert_equal 0, @importer.process(enqueue: true)[:ping_jobs]
    assert_empty PingWorker.jobs
    assert_equal 1, GithubEventImporter.new(@host, source: :gharchive).process([push.deep_stringify_keys])[:ping_jobs]
    travel 8.days do
      assert_equal 1, @importer.preview[:ping_jobs]
    end

    replacement = event('PushEvent', 'owner/fork')
    replacement[:repo][:id] = 456
    stub_request(:get, @url).to_return(body: archive([replacement, push]))
    assert_equal 1, @importer.preview[:ping_jobs]

    push[:repo].delete(:id)
    stub_request(:get, @url).to_return(body: archive([push]))
    assert_equal 1, @importer.preview[:ping_jobs]
    stub_request(:get, @url).to_return(body: archive([replacement]))
    assert_equal 1, @importer.preview[:ping_jobs]
  end

  test 'an independent ping makes a previously rejected fork eligible for OpenDigger again' do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    create(:owner, host: @host, login: 'owner')
    attributes = { owner: 'owner', full_name: 'owner/fork', uuid: '123', created_at: 1.day.ago, updated_at: 1.hour.ago, fork: true }
    Hosts::Github.any_instance.stubs(:fetch_repository).returns(attributes)
    SyncRepositoryWorker.new.perform(@host.id, 'owner/fork', 'opendigger')
    PingWorker.new.perform(@host.name, 'owner/fork')
    SyncRepositoryWorker.drain
    repo = @host.repositories.find_by!(uuid: '123')
    repo.update_column(:last_synced_at, 8.days.ago)
    push = event('PushEvent', 'owner/fork')
    push[:repo][:id] = 123
    stub_request(:get, @url).to_return(body: archive([push]))

    @importer.process(enqueue: true)
    PingWorker.drain
    assert_equal [[repo.id, false]], UpdateRepositoryWorker.jobs.pluck('args')
  end

  test 'recognizes a renamed fork by GitHub ID' do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    OpenDiggerImporter.remember_fork(789)
    create(:owner, host: @host, login: 'owner')
    known = create(:repository, host: @host, full_name: 'owner/old', owner: 'owner', uuid: '789', fork: true)
    push = event('PushEvent', 'owner/renamed')
    push[:repo][:id] = 789
    stub_request(:get, @url).to_return(body: archive([push]))
    REDIS.stubs(:exists?).with(@key).returns(false)
    REDIS.stubs(:set).with(@key, '1', ex: 7.days.to_i)
    Hosts::Github.any_instance.stubs(:fetch_repository).with('owner/renamed')
      .returns(owner: 'owner', created_at: 1.day.ago, updated_at: 1.hour.ago, fork: true, uuid: '789', full_name: 'owner/renamed')

    @importer.import
    PingWorker.drain
    SyncRepositoryWorker.drain
    assert_equal 'owner/renamed', known.reload.full_name
  end

  test 'a new owner is fetched after commit without crawling their repositories' do
    stub_request(:get, @url).to_return(body: archive([event('PublicEvent', 'alice/source')]))
    REDIS.stubs(:exists?).with(@key).returns(false)
    REDIS.stubs(:set).with(@key, '1', ex: 7.days.to_i)
    Hosts::Github.any_instance.stubs(:fetch_repository).with('alice/source')
      .returns(owner: 'Alice', uuid: '123', full_name: 'Alice/source', created_at: 1.day.ago, updated_at: 1.hour.ago)
    Hosts::Github.any_instance.expects(:load_owner_repos_names).never

    @importer.import
    PingWorker.drain
    Repository.transaction do
      SyncRepositoryWorker.drain
      assert_empty SyncOwnerWorker.jobs
    end

    assert @host.find_repository('alice/source')
    assert_empty @host.owners
    assert_equal 1, SyncOwnerWorker.jobs.size
    Hosts::Github.any_instance.expects(:fetch_owner).with('alice').returns(login: 'Alice', uuid: '456', kind: 'user')
    SyncOwnerWorker.drain
    assert_equal 'Alice', @host.owners.sole.login
    assert_empty SyncRepositoryWorker.jobs
  end

  test 'retrying a committed discovery recovers a failed owner enqueue' do
    Hosts::Github.any_instance.expects(:fetch_repository).once.returns(
      owner: 'Alice', full_name: 'Alice/source', uuid: '123', created_at: 1.day.ago, updated_at: Time.current
    )
    worker = SyncRepositoryWorker.new
    SyncOwnerWorker.expects(:perform_async).raises(IOError)
    assert_raises(IOError) { worker.perform(@host.id, 'alice/source', 'opendigger') }
    assert @host.find_repository('alice/source')
    SyncOwnerWorker.unstub(:perform_async)

    worker.perform(@host.id, 'alice/source', 'opendigger')
    assert_equal [[@host.id, 'alice', 'opendigger']], SyncOwnerWorker.jobs.pluck('args')
  end

  test 'a concurrent owner insert satisfies the profile lookup without a crawl' do
    Hosts::Github.any_instance.expects(:fetch_owner).returns(login: 'Alice', uuid: '456', kind: 'user')
    Hosts::Github.any_instance.expects(:load_owner_repos_names).never
    Owner.any_instance.expects(:save!).with do
      Owner.insert_all!([{ host_id: @host.id, login: 'Alice', uuid: '456' }])
      true
    end.raises(ActiveRecord::RecordNotUnique)

    owner = SyncOwnerWorker.new.perform(@host.id, 'alice', 'opendigger')
    assert_equal @host.owners.sole, owner
    assert_empty SyncOwnerWorker.jobs
  end

  test 'a conflicting owner identity still fails the profile lookup' do
    Hosts::Github.any_instance.expects(:fetch_owner).returns(login: 'Alice', uuid: '456', kind: 'user')
    Owner.any_instance.expects(:save!).with do
      Owner.insert_all!([{ host_id: @host.id, login: 'Alice', uuid: '789' }])
      true
    end.raises(ActiveRecord::RecordNotUnique)

    assert_raises(ActiveRecord::RecordNotUnique) { SyncOwnerWorker.new.perform(@host.id, 'alice', 'opendigger') }
  end

  test 'rolled back discoveries do not enqueue an owner' do
    Hosts::Github.any_instance.stubs(:fetch_repository).returns(
      owner: 'alice', full_name: 'alice/source', uuid: '123', created_at: 1.day.ago, updated_at: Time.current
    )
    Repository.transaction do
      SyncRepositoryWorker.new.perform(@host.id, 'alice/source', 'opendigger')
      assert @host.find_repository('alice/source')
      raise ActiveRecord::Rollback
    end
    assert_empty SyncOwnerWorker.jobs
  end

  test 'leaves an incomplete archive retryable' do
    stub_request(:get, @url).to_return(body: archive([event('PublicEvent', 'owner/new')])[0...-5])
    REDIS.expects(:exists?).with(@key).returns(false)
    REDIS.expects(:set).never
    assert_raises(Zlib::Error) { @importer.import }
    assert_empty PingWorker.jobs
  end

  def event(type, name, ref_type = nil)
    { type: type, repo: { name: name }, payload: { ref_type: ref_type } }
  end

  def archive(events)
    ActiveSupport::Gzip.compress(events.map(&:to_json).join("\n"))
  end
end
