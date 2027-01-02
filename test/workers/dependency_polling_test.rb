require 'test_helper'

class DependencyPollingTest < ActiveSupport::TestCase
  setup do
    SidekiqUniqueJobs.config.stubs(:lock_prefix).returns("polling:#{SecureRandom.uuid}")
    REDIS.del("repositories:pending_dependencies:cursor")
    ParseDependenciesWorker.clear
    UpdateMetadataFilesWorker.clear
    ParseTagDependenciesWorker.clear
    Sidekiq::Testing.server_middleware { |chain| chain.add SidekiqUniqueJobs::Middleware::Server }
  end

  teardown do
    UpdateMetadataFilesWorker.clear
    REDIS.del("repositories:pending_dependencies:cursor")
    Sidekiq::Testing.server_middleware { |chain| chain.remove SidekiqUniqueJobs::Middleware::Server }
  end

  test 'repository polls until Parser returns dependencies' do
    check_polling(create(:github_repository), ParseDependenciesWorker)
  end

  test 'tag polls until Parser returns dependencies' do
    check_polling(create(:tag, repository: create(:github_repository)), ParseTagDependenciesWorker)
  end

  test 'a failed poll keeps its lock for retry and a terminal error releases it' do
    record = create(:github_repository, dependency_job_id: SecureRandom.uuid)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/#{record.dependency_job_id}")
      .to_timeout.then.to_return(body: { status: 'error' }.to_json)

    record.parse_dependencies_async
    job = ParseDependenciesWorker.jobs.sole.deep_dup
    assert_raises(Faraday::TimeoutError) { ParseDependenciesWorker.perform_one }
    assert_not record.reload.parse_dependencies_async
    ParseDependenciesWorker.process_job(job)
    assert_nil record.reload.dependency_job_id
    assert_empty ParseDependenciesWorker.jobs
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url })
      .to_return(body: { id: SecureRandom.uuid, status: 'error' }.to_json)
    assert record.parse_dependencies_async
    ParseDependenciesWorker.perform_one
  end

  test 'a direct repository parse schedules its own follow-up' do
    record = create(:github_repository)
    id = SecureRandom.uuid
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url })
      .to_return(body: { id: id, status: 'queued' }.to_json)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/#{id}").to_return(body: { status: 'error' }.to_json)

    record.parse_dependencies
    assert_equal id, record.reload.dependency_job_id
    assert_in_delta 30.seconds.from_now.to_f, ParseDependenciesWorker.jobs.sole.fetch('at'), 2
    ParseDependenciesWorker.perform_one
    assert_nil record.reload.dependency_job_id
  end

  test 'extra details uses the completed archive after a full tree without attributes' do
    repo = create(:github_repository, files_changed: true, default_branch: 'main', pushed_at: 1.hour.ago,
                  tags_last_synced_at: Time.current)
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil)
    tree = stub_request(:get, "https://api.github.com/repos/#{repo.full_name}/git/trees/main?recursive=true")
      .to_return(headers: { 'Content-Type' => 'application/json' },
                 body: { truncated: false, tree: [{ type: 'blob', path: 'README.md' }] }.to_json)
    UpdateMetadataFilesWorker.new.perform(repo.id)
    assert_equal false, repo.reload.metadata['has_gitattributes']

    id = SecureRandom.uuid
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: repo.download_url })
      .to_return(body: { id: id, status: 'queued' }.to_json)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/#{id}")
      .to_return(body: { status: 'complete', url: repo.download_url, results: {
        manifests: [], metadata_paths: %w[README.md .github/SECURITY.md]
      } }.to_json)

    SyncExtraDetailsWorker.new.perform(repo.id)
    ParseDependenciesWorker.perform_one
    UpdateMetadataFilesWorker.drain

    assert_equal '.github/SECURITY.md', repo.reload.metadata.dig('files', 'security')
    assert_requested tree, times: 1
  end

  def pending_metadata_repo
    repo = create(:github_repository, files_changed: true, default_branch: 'main', pushed_at: 1.hour.ago,
                  tags_last_synced_at: Time.current, last_synced_at: Time.current, private: false,
                  metadata: { has_gitattributes: false, gitattributes_checked_at: Time.current.iso8601 })
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: repo.download_url })
      .to_return(body: { id: 'original', status: 'queued' }.to_json)
      .then.to_return(body: { id: 'replacement', status: 'queued' }.to_json)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/replacement")
      .to_return(body: { status: 'complete', url: repo.download_url, results: {
        manifests: [], metadata_paths: ['README.md']
      } }.to_json)
    SyncExtraDetailsWorker.new.perform(repo.id)
    repo.reload
  end

  test 'a failed metadata enqueue leaves the Parser job available to the retry' do
    repo = pending_metadata_repo
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/original")
      .to_return(body: { status: 'complete', url: repo.download_url, results: {
        manifests: [], metadata_paths: ['README.md']
      } }.to_json)
    poll = ParseDependenciesWorker.jobs.sole.deep_dup
    UpdateMetadataFilesWorker.stubs(:perform_async).raises(RedisClient::ConnectionError)
    assert_raises(RedisClient::ConnectionError) { ParseDependenciesWorker.perform_one }
    assert_equal 'original', repo.reload.dependency_job_id

    UpdateMetadataFilesWorker.unstub(:perform_async)
    ParseDependenciesWorker.process_job(poll)
    assert_nil repo.reload.dependency_job_id
    UpdateMetadataFilesWorker.perform_one
    assert_equal 'README.md', repo.reload.metadata.dig('files', 'readme')
    refute repo.metadata.key?('pending_metadata_push')
  end

  test 'a replacement after a 404 still refreshes metadata' do
    repo = pending_metadata_repo
    Repository.any_instance.stubs(:sync)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/original").to_return(status: 404)
    ParseDependenciesWorker.perform_one
    assert_equal 'replacement', repo.reload.dependency_job_id
    ParseDependenciesWorker.perform_one
    UpdateMetadataFilesWorker.drain
    assert_equal 'README.md', repo.reload.metadata.dig('files', 'readme')
    refute repo.metadata.key?('pending_metadata_push')
  end

  test 'a fresh parse takes over a pending metadata refresh' do
    repo = pending_metadata_repo
    assert ParseDependenciesWorker.perform_async(repo.id, true)
    ParseDependenciesWorker.jobs.reverse!
    ParseDependenciesWorker.drain
    UpdateMetadataFilesWorker.drain
    assert_equal 'README.md', repo.reload.metadata.dig('files', 'readme')
  end

  test 'an older poll does not repeat a newer push tree lookup' do
    repo = pending_metadata_repo
    repo.update!(pushed_at: 1.minute.ago, files_changed: true)
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/original")
      .to_return(body: { id: 'original', status: 'queued' }.to_json)
      .then.to_return(body: { status: 'complete', url: repo.download_url, results: { manifests: [] } }.to_json)
    tree = stub_request(:get, "https://api.github.com/repos/#{repo.full_name}/git/trees/main?recursive=true")
      .to_return(headers: { 'Content-Type' => 'application/json' },
                 body: { truncated: false, tree: [{ type: 'blob', path: 'README.md' }] }.to_json)
    SyncExtraDetailsWorker.new.perform(repo.id)
    ParseDependenciesWorker.drain
    UpdateMetadataFilesWorker.drain
    assert_requested tree, times: 1
    refute repo.reload.metadata.key?('pending_metadata_push')
  end

  test 'the next push after 30 days rechecks the tree for hidden attributes' do
    repo = create(:github_repository, files_changed: true, default_branch: 'main', pushed_at: 1.hour.ago,
                  tags_last_synced_at: Time.current,
                  metadata: { has_gitattributes: false, gitattributes_checked_at: 31.days.ago.iso8601 })
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil)
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: repo.download_url })
      .to_return(body: { id: 'new', status: 'queued' }.to_json)
    stub_request(:get, "https://api.github.com/repos/#{repo.full_name}/git/trees/main?recursive=true")
      .to_return(headers: { 'Content-Type' => 'application/json' },
                 body: { truncated: false, tree: [{ type: 'blob', path: '.gitattributes' }] }.to_json)
    SyncExtraDetailsWorker.new.perform(repo.id)
    assert_equal true, repo.reload.metadata['has_gitattributes']
  end

  test 'an older Parser response without paths falls back to the GitHub tree' do
    repo = create(:github_repository, files_changed: true, default_branch: 'main', pushed_at: 1.hour.ago,
                  tags_last_synced_at: Time.current, metadata: { has_gitattributes: false, gitattributes_checked_at: Time.current.iso8601 })
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil)
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: repo.download_url })
      .to_return(body: { status: 'complete', url: repo.download_url, results: { manifests: [] } }.to_json)
    stub_request(:get, "https://api.github.com/repos/#{repo.full_name}/git/trees/main?recursive=true")
      .to_return(headers: { 'Content-Type' => 'application/json' },
                 body: { truncated: false, tree: %w[.gitattributes README.md].map { |path| { type: 'blob', path: path } } }.to_json)
    SyncExtraDetailsWorker.new.perform(repo.id)
    UpdateMetadataFilesWorker.drain
    assert_equal true, repo.reload.metadata['has_gitattributes']
    assert_equal 'README.md', repo.metadata.dig('files', 'readme')
  end

  test 'extra details leaves the first status check to the scheduled poll' do
    record = create(:github_repository, fork: false, files_changed: true, pushed_at: 1.day.ago)
    submit = stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url })
      .to_return(body: { id: 'first', status: 'queued' }.to_json)
    poll = stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/first")
      .to_return(body: { status: 'complete', results: { manifests: [] } }.to_json)
    Repository.any_instance.stubs(:update_metadata_files)
    GithubTagChecks.stubs(:enqueue)

    SyncExtraDetailsWorker.new.perform(record.id)
    assert_not_requested poll
    assert_equal [record.id, false, 'first'], ParseDependenciesWorker.jobs.sole['args']
    assert_in_delta 30.seconds.from_now.to_f, ParseDependenciesWorker.jobs.sole['at'], 2
    ParseDependenciesWorker.perform_one

    assert_requested submit, times: 1
    assert_requested poll, times: 1
    assert record.reload.dependencies_parsed_at
    assert_nil record.dependency_job_id
  end

  test 'extra details checks an existing pending job just once after a push' do
    record = create(:github_repository, fork: false, files_changed: true, pushed_at: 1.day.ago,
                    dependencies_parsed_at: 2.days.ago, dependency_job_id: 'existing')
    poll = stub_pending_poll(record)
    Repository.any_instance.stubs(:update_metadata_files)
    GithubTagChecks.stubs(:enqueue)

    SyncExtraDetailsWorker.new.perform(record.id)

    assert_requested poll, times: 1
    assert_equal [record.id, false, 'existing'], ParseDependenciesWorker.jobs.sole['args']
  end

  test 'extra details updates metadata and queues tags before checking an older pending job after a recent parse' do
    record = create(:github_repository, fork: false, files_changed: true, pushed_at: 1.day.ago,
                    dependencies_parsed_at: 1.hour.ago, dependency_job_id: 'existing')
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/existing").to_raise(Faraday::SSLError)
    Repository.any_instance.expects(:update_metadata_files)
    GithubTagChecks.expects(:enqueue).with(record.id)

    assert_raises(Faraday::SSLError) { SyncExtraDetailsWorker.new.perform(record.id) }
  end

  test 'extra details defers the first poll of a replacement for an expired job' do
    record = create(:github_repository, fork: false, private: false, files_changed: true, pushed_at: 1.day.ago,
                    last_synced_at: Time.current, dependency_job_id: 'expired')
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/expired").to_return(status: 404)
    submit = stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url })
      .to_return(body: { id: 'new', status: 'queued' }.to_json)
    Repository.any_instance.stubs(:update_metadata_files)
    GithubTagChecks.stubs(:enqueue)

    SyncExtraDetailsWorker.new.perform(record.id)

    assert_requested submit, times: 1
    assert_not_requested :get, "#{PARSER_DOMAIN}/api/v1/jobs/new"
    assert_equal [record.id, false, 'new'], ParseDependenciesWorker.jobs.sole['args']
  end

  test 'the scheduled poll skips a parse completed by another worker' do
    record = create(:github_repository, fork: false, files_changed: true, pushed_at: 1.day.ago)
    submit = stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url })
      .to_return(body: { id: 'first', status: 'queued' }.to_json)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/first")
      .to_return(body: { status: 'complete', results: { manifests: [] } }.to_json)
    Repository.any_instance.stubs(:update_metadata_files)
    GithubTagChecks.stubs(:enqueue)

    SyncExtraDetailsWorker.new.perform(record.id)
    record.reload.parse_dependencies
    assert record.reload.dependencies_parsed_at
    ParseDependenciesWorker.perform_one

    assert_requested submit, times: 1
    assert_nil record.reload.dependency_job_id
    assert_empty ParseDependenciesWorker.jobs
  end

  test 'a transient Redis failure retries the repository poll without repeating the parse' do
    record = create(:github_repository, dependency_job_id: SecureRandom.uuid)
    poll = stub_pending_poll(record)
    ParseDependenciesWorker.expects(:perform_in).with(10.minutes, record.id, false, record.dependency_job_id).twice
      .raises(RedisClient::ConnectionError).then.returns('scheduled')
    Rails.error.expects(:report).never

    record.parse_dependencies_async
    ParseDependenciesWorker.perform_one
    assert_requested poll, times: 1
  end

  test 'a persistent enqueue failure reports the tag and keeps its Parser reference' do
    tag = create(:tag, repository: create(:github_repository), dependency_job_id: SecureRandom.uuid)
    id = tag.dependency_job_id
    stub_pending_poll(tag)
    error = RedisClient::ReadTimeoutError.new('timed out')
    ParseTagDependenciesWorker.expects(:perform_in).with(10.minutes, tag.id).times(3).raises(error)
    Rails.error.expects(:report).with(error, handled: true,
      context: { worker: 'ParseTagDependenciesWorker', record_id: tag.id })

    tag.parse_dependencies_async
    ParseTagDependenciesWorker.perform_one
    assert_equal id, tag.reload.dependency_job_id
  end

  test 'a duplicate after a Redis failure reports the uncertain enqueue' do
    record = create(:github_repository, dependency_job_id: SecureRandom.uuid)
    stub_pending_poll(record)
    error = RedisClient::ConnectionError.new('connection lost')
    ParseDependenciesWorker.expects(:perform_in).twice.raises(error).then.returns(nil)
    Rails.error.expects(:report).with(error, handled: true,
      context: { worker: 'ParseDependenciesWorker', record_id: record.id })

    record.parse_dependencies_async
    ParseDependenciesWorker.perform_one
  end

  test 'a fresh parse replaces an old job and polls the replacement without duplicate submissions' do
    record = create(:github_repository, dependency_job_id: 'old', fork: true)
    manifest = create(:manifest, repository: record, ecosystem: 'npm', filepath: 'yarn.lock', kind: 'lockfile', sha: nil)
    create(:dependency, repository: record, manifest: manifest, package_name: 'base62')
    submit = stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url })
      .to_return(body: { status: 'queued', id: 'replacement' }.to_json)
    file = { path: 'yarn.lock', ecosystem: 'npm', kind: 'lockfile', dependencies: [{ name: 'other' }] }
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/replacement")
      .to_return(body: { status: 'complete', results: { manifests: [file] } }.to_json)

    assert ParseDependenciesWorker.perform_async(record.id, true)
    assert_not ParseDependenciesWorker.perform_async(record.id, true)
    ParseDependenciesWorker.perform_one
    assert_equal 'replacement', record.reload.dependency_job_id
    assert_in_delta 30.seconds.from_now.to_f, ParseDependenciesWorker.jobs.sole.fetch("at"), 2
    assert_equal [record.id, false, 'replacement'], ParseDependenciesWorker.jobs.sole['args']
    assert_not record.parse_dependencies_async
    ParseDependenciesWorker.perform_one
    assert_requested submit, times: 1
    assert_equal ['other'], manifest.dependencies.reload.pluck(:package_name)
    assert_nil record.reload.dependency_job_id
  end

  test 'a Parser 502 retries the same pending job and counts the gateway failure' do
    repo = create(:github_repository, dependency_job_id: 'pending')
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/pending").to_return(status: 502)
    Appsignal.expects(:increment_counter).with('parser_bad_gateway', 1).once
    assert_raises(Repository::ParserBadGateway) { ParseDependenciesWorker.new.perform(repo.id) }
    assert_equal 'pending', repo.reload.dependency_job_id
  end

  test 'a transient submission or poll failure retries without recording a successful parse' do
    record = create(:github_repository, dependencies_parsed_at: 1.month.ago)
    before = record.reload.dependencies_parsed_at
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url })
      .to_return(status: 429).then.to_return(body: { id: 'submitted', status: 'queued' }.to_json)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/submitted")
      .to_return(status: 503).then.to_return(body: { status: 'error' }.to_json)

    record.parse_dependencies_async
    2.times do
      job = ParseDependenciesWorker.jobs.sole.deep_dup
      assert_raises(Faraday::ServerError) { ParseDependenciesWorker.perform_one }
      ParseDependenciesWorker.process_job(job)
    end
    assert_nil record.reload.dependency_job_id
    assert_equal before, record.dependencies_parsed_at
    assert_empty ParseDependenciesWorker.jobs
  end

  test 'an expired parse syncs the forge and reparses an unchanged project at its new location' do
    repo = create(:github_repository, uuid: '123', dependency_job_id: 'old', last_synced_at: 1.year.ago,
      pushed_at: 2.months.ago, dependencies_parsed_at: 1.month.ago)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/old").to_return(status: 404)
    Hosts::Github.any_instance.expects(:fetch_repository).with('123').returns(
      created_at: repo.created_at, full_name: 'org/moved', owner: 'org', default_branch: 'main', pushed_at: repo.pushed_at)
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs")
      .with(query: { url: 'https://codeload.github.com/org/moved/tar.gz/refs/heads/main' })
      .to_return(body: { status: 'queued', id: 'new' }.to_json)

    repo.parse_dependencies_async
    ParseDependenciesWorker.perform_one
    assert_equal 'new', repo.reload.dependency_job_id
    assert_in_delta 30.seconds.from_now.to_f, ParseDependenciesWorker.jobs.sole.fetch('at'), 2
  end

  test 'a forge 404 retires the expired job without submitting an archive' do
    repo = create(:github_repository, dependency_job_id: 'old')
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/old").to_return(status: 404)
    Hosts::Github.any_instance.expects(:fetch_repository).raises(Octokit::NotFound)

    repo.parse_dependencies_async
    ParseDependenciesWorker.perform_one
    assert_equal 'Removed', repo.reload.status
    assert_nil repo.dependency_job_id
    assert_empty ParseDependenciesWorker.jobs
  end

  test 'an expired parse skips a hidden owner even with recent metadata' do
    repo = create(:github_repository, dependency_job_id: 'old', last_synced_at: 1.day.ago)
    create(:owner, host: repo.host, login: repo.owner, hidden: true)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/old").to_return(status: 404)

    repo.parse_dependencies_async
    ParseDependenciesWorker.perform_one
    assert_nil repo.reload.dependency_job_id
    assert_nil repo.dependencies_parsed_at
  end

  test 'a sweep advances past cooled-down jobs and wraps after reaching the last repository' do
    host = create(:github_host)
    first = create(:repository, host: host, dependency_job_id: SecureRandom.uuid)
    later = create(:repository, host: host, dependency_job_id: SecureRandom.uuid, id: first.id + 1_000_000)
    key = Repository.dependency_recovery_key(first.dependency_job_id)
    REDIS.set(key, 1, ex: 60)

    Repository.parse_dependencies_async
    assert_empty ParseDependenciesWorker.jobs
    Repository.parse_dependencies_async
    assert_equal [later.id, false, later.dependency_job_id], ParseDependenciesWorker.jobs.sole['args']
    REDIS.del(key)
    Repository.parse_dependencies_async
    assert_equal [later.id, first.id], ParseDependenciesWorker.jobs.map { |job| job['args'].first }
  ensure
    REDIS.del(key) if key
  end

  [Faraday::TimeoutError, Faraday::ConnectionFailed, Faraday::SSLError].each do |error|
    test "expired job recovery backs off after a forge #{error}" do
      job_id = SecureRandom.uuid
      host = create(:host, kind: 'gitlab', url: 'https://forge.example.org')
      repo = create(:repository, host: host, uuid: '140', dependency_job_id: job_id, last_synced_at: 2.months.ago)
      key = Repository.dependency_recovery_key(job_id)
      stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/#{job_id}").to_return(status: 404)
      lookup = stub_request(:get, "#{host.url}/api/v4/projects/140?license=true").to_raise(error)

      2.times { ParseDependenciesWorker.new.perform(repo.id, false, job_id) }

      assert_requested lookup, times: 1
      assert_in_delta 1.day.to_i, REDIS.ttl(key), 5
      assert_equal job_id, repo.reload.dependency_job_id
      assert_nil repo.dependencies_parsed_at
    ensure
      REDIS.del(key) if key
    end
  end

  test 'expired job recovery respects the forge retry delay without starting a cooldown' do
    job_id = SecureRandom.uuid
    host = create(:host, kind: 'gitlab', url: 'https://limited.example.org')
    repo = create(:repository, host: host, uuid: '140', dependency_job_id: job_id, last_synced_at: 2.months.ago)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/#{job_id}").to_return(status: 404)
    lookup = stub_request(:get, "#{host.url}/api/v4/projects/140?license=true")
      .to_return(status: 429, headers: { 'Retry-After' => '120' })

    worker = ParseDependenciesWorker.new
    error = assert_raises(GitlabRateLimit::TooManyRequests) { worker.perform(repo.id, false, job_id) }
    assert_in_delta 120, error.retry_after, 1
    assert_raises(GitlabRateLimit::Deferred) { worker.perform(repo.id, false, job_id) }
    assert_requested lookup, times: 1
    assert_not REDIS.exists?(Repository.dependency_recovery_key(job_id))
    assert_equal job_id, repo.reload.dependency_job_id
  ensure
    REDIS.del("gitlab_rate_limit:#{Rails.env}:limited.example.org")
  end

  test 'a Parser timeout after recovery still raises for retry' do
    job_id = SecureRandom.uuid
    repo = create(:github_repository, dependency_job_id: job_id, last_synced_at: 1.hour.ago)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/#{job_id}").to_return(status: 404)
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: repo.download_url }).to_timeout

    assert_raises(Faraday::TimeoutError) { ParseDependenciesWorker.new.perform(repo.id, false, job_id) }
    assert_not REDIS.exists?(Repository.dependency_recovery_key(job_id))
    assert_equal job_id, repo.reload.dependency_job_id
  end

  test 'inconclusive recovery backs off for this job and keeps the reparse pending' do
    job_id = SecureRandom.uuid
    repo = create(:github_repository, dependency_job_id: job_id)
    key = Repository.dependency_recovery_key(job_id)
    poll = stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/#{job_id}").to_return(status: 404)
    Hosts::Github.any_instance.expects(:fetch_repository).once.returns(nil)

    repo.parse_dependencies_async
    ParseDependenciesWorker.perform_one
    assert_equal job_id, repo.reload.dependency_job_id
    assert_nil repo.dependencies_parsed_at
    assert_in_delta 1.day.to_i, REDIS.ttl(key), 5
    Repository.parse_dependencies_async
    assert_empty ParseDependenciesWorker.jobs
    assert_requested poll, times: 1

    repo.update_column(:dependency_job_id, 'replacement')
    Repository.parse_dependencies_async
    assert_equal [repo.id, false, 'replacement'], ParseDependenciesWorker.jobs.sole['args']
  ensure
    REDIS.del(key) if key
  end

  test 'a scheduled sweep does not block a real parse after inline completion' do
    repo = create(:github_repository, dependency_job_id: 'old')
    Repository.parse_dependencies_async
    repo.update_column(:dependency_job_id, nil)
    assert repo.parse_dependencies_async
    assert_not repo.parse_dependencies_async
    ParseDependenciesWorker.perform_one
    assert_equal [repo.id], ParseDependenciesWorker.jobs.sole['args']
  end

  test 'a scheduled sweep neither delays a fresh poll nor polls its replacement' do
    repo = create(:github_repository, dependency_job_id: 'old')
    Repository.parse_dependencies_async
    assert ParseDependenciesWorker.perform_async(repo.id, true)
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: repo.download_url })
      .to_return(body: { status: 'queued', id: 'new' }.to_json)
    ParseDependenciesWorker.jobs.reverse!
    ParseDependenciesWorker.perform_one
    ParseDependenciesWorker.perform_one
    assert_equal 'new', repo.reload.dependency_job_id
    assert_in_delta 30.seconds.from_now.to_f, ParseDependenciesWorker.jobs.sole.fetch('at'), 2
  end

  test 'overlapping 404s submit only one replacement' do
    repo = create(:github_repository, dependency_job_id: 'old', last_synced_at: Time.current)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/old").to_return(status: 404)
    submit = stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: repo.download_url }).to_return do
      assert_equal :deferred, repo.parse_dependencies
      { body: { status: 'queued', id: 'new' }.to_json }
    end
    Repository.parse_dependencies_async
    ParseDependenciesWorker.perform_one
    assert_requested submit, times: 1
    assert_equal 'new', repo.reload.dependency_job_id
  end

  test 'a late 404 does not restart a completed parse' do
    repo = create(:github_repository, dependency_job_id: 'old')
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/old").to_return do
      repo.update_columns(dependency_job_id: nil, dependencies_parsed_at: Time.current)
      { status: 404 }
    end
    repo.parse_dependencies_async
    ParseDependenciesWorker.perform_one
    assert_nil repo.reload.dependency_job_id
    assert repo.dependencies_parsed_at
  end

  test 'a late response cannot replace a newer job' do
    record = create(:github_repository, dependency_job_id: 'old')
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/old").to_return do
      record.update_column(:dependency_job_id, 'new')
      { body: { status: 'complete', results: { manifests: [] } }.to_json }
    end
    record.parse_dependencies_async
    ParseDependenciesWorker.perform_one
    assert_equal 'new', record.reload.dependency_job_id
    assert_nil record.dependencies_parsed_at
  end

  test 'failed files keep previous dependencies while valid files update' do
    record = create(:github_repository, dependency_job_id: 'partial', dependencies_parsed_at: 1.month.ago)
    before = record.reload.dependencies_parsed_at
    manifest = create(:manifest, repository: record, ecosystem: 'npm', filepath: 'package.json')
    create(:dependency, repository: record, manifest: manifest, package_name: 'keep')
    files = [
      { path: 'package.json', ecosystem: 'npm', kind: 'manifest', success: false, dependencies: [] },
      { path: 'yarn.lock', ecosystem: 'npm', kind: 'lockfile', success: true, dependencies: [{ name: 'added' }] }
    ]
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/partial")
      .to_return(body: { status: 'complete', results: { manifests: files } }.to_json)

    record.parse_dependencies_async
    ParseDependenciesWorker.perform_one
    assert_nil record.reload.dependency_job_id
    assert_equal before, record.dependencies_parsed_at
    assert_equal %w[added keep], Dependency.where(repository_id: record.id).pluck(:package_name).sort
  end

  test 'a fresh request schedules its own poll and the old poll skips the replacement' do
    record = create(:github_repository, dependency_job_id: 'old')
    assert ParseDependenciesWorker.perform_in(10.minutes, record.id, false, 'old')
    assert ParseDependenciesWorker.perform_async(record.id, true)
    assert_not ParseDependenciesWorker.perform_async(record.id, true)
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url })
      .to_return(body: { status: 'queued', id: 'new' }.to_json)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/new")
      .to_return(body: { status: 'complete', results: { manifests: [] } }.to_json)

    ParseDependenciesWorker.jobs.reverse!
    ParseDependenciesWorker.perform_one
    assert_equal 'new', record.reload.dependency_job_id
    ParseDependenciesWorker.perform_one
    assert_nil record.reload.dependencies_parsed_at
    assert_equal [record.id, false, 'new'], ParseDependenciesWorker.jobs.sole['args']
    ParseDependenciesWorker.perform_one
    assert record.reload.dependencies_parsed_at
  end

  test 'a previous inline completion during submission cannot lose the replacement' do
    record = create(:github_repository, dependency_job_id: 'old')
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url }).to_return do
      record.record_dependency_parsing('status' => 'complete', 'results' => { 'manifests' => [] })
      { body: { status: 'queued', id: 'new' }.to_json }
    end
    ParseDependenciesWorker.perform_async(record.id, true)
    ParseDependenciesWorker.perform_one
    assert_equal 'new', record.reload.dependency_job_id
    assert_nil record.dependencies_parsed_at
  end

  test 'a rejected refresh retires the previous job' do
    record = create(:github_repository, dependency_job_id: 'old')
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url }).to_return(status: 422)
    ParseDependenciesWorker.perform_async(record.id, true)
    ParseDependenciesWorker.perform_one
    assert_nil record.reload.dependency_job_id
    assert_nil record.dependencies_parsed_at
    assert_empty ParseDependenciesWorker.jobs
  end

  test 'malformed completion retains dependencies and stops polling' do
    record = create(:github_repository, dependency_job_id: 'bad')
    manifest = create(:manifest, repository: record)
    dep = create(:dependency, repository: record, manifest: manifest)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/bad").to_return(body: { status: 'complete', results: {} }.to_json)
    Rails.error.expects(:report).once
    record.parse_dependencies_async
    ParseDependenciesWorker.perform_one
    assert_nil record.reload.dependency_job_id
    assert_nil record.dependencies_parsed_at
    assert Dependency.exists?(dep.id)
    assert_empty ParseDependenciesWorker.jobs
  end

  test 'dependency sweep spreads new parses and pending polls across the interval' do
    cursor = "repositories:missing_dependencies:cursor"
    host = create(:github_host)
    pending = 2.times.map { create(:repository, host: host, dependency_job_id: SecureRandom.uuid) }
    create(:repository, host: host, dependency_job_id: 'removed', status: 'Removed')
    create(:repository, host: host, dependency_job_id: 'private', private: true)
    missing = 3.times.map { |i| create(:repository, host: host, full_name: "org/missing#{i}", status: nil, fork: false) }
    keys = missing.map { |repo| "repositories:dependency_failure:#{repo.id}" }
    REDIS.del(cursor, *keys)
    Sidekiq::Queue.stubs(:new).with('dependencies').returns(stub(size: 0))

    freeze_time do
      Repository.parse_dependencies_async
      polls, scheduled = ParseDependenciesWorker.jobs.partition { |job| job['args'].size == 3 }
      assert_equal pending.map(&:id).sort, polls.map { |job| job['args'].first }.sort
      assert_equal [Time.now.to_f, 7.5.minutes.from_now.to_f], polls.pluck('at')
      assert_not ParseDependenciesWorker.perform_async(*polls.first['args'])
      pending.each { |repo| repo.update_column(:dependency_job_id, nil) }
      2.times { ParseDependenciesWorker.perform_one }
      assert_equal missing.map { |repo| [repo.id] }, scheduled.pluck('args')
      assert_equal [Time.now, 5.minutes.from_now, 10.minutes.from_now].map(&:to_f), scheduled.pluck('at')
      assert_not missing.last.parse_dependencies_async
    end
  ensure
    REDIS.del(cursor)
  end

  test 'missing dependency sweep defers first failures and still queues other repositories' do
    host = create(:github_host)
    failed, partial, other = 3.times.map { |i| create(:repository, host: host, full_name: "org/repo#{i}", status: nil, fork: false) }
    keys = [failed, partial, other].map { |r| "repositories:dependency_failure:#{r.id}" }
    cursor = "repositories:missing_dependencies:cursor"
    REDIS.del(cursor, *keys)
    failed.record_dependency_parsing('status' => 'error')
    partial.record_dependency_parsing('status' => 'complete', 'results' => { 'manifests' => [
      { 'path' => 'package.json', 'ecosystem' => 'npm', 'dependencies' => nil }
    ] })
    Sidekiq::Queue.stubs(:new).with('dependencies').returns(stub(size: 0))
    Repository.parse_dependencies_async
    assert_equal [[other.id]], ParseDependenciesWorker.jobs.pluck('args')
    keys.first(2).each { |key| assert_in_delta 1.day.to_i, REDIS.ttl(key), 5 }
  ensure
    REDIS.del(cursor, *keys) if cursor
  end

  test 'Parser downtime does not interrupt metadata or release syncing' do
    record = create(:github_repository, fork: false, files_changed: true, pushed_at: 1.day.ago)
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url }).to_return(status: 503)
    record.expects(:update_metadata_files)
    GithubTagChecks.expects(:enqueue).with(record.id)
    record.expects(:sync_scorecard_async)
    record.sync_extra_details
    assert_equal [record.id], ParseDependenciesWorker.jobs.sole['args']
    assert_not record.reload.files_changed?
  end

  def stub_pending_poll(record)
    id = record.dependency_job_id
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/#{id}")
      .to_return(body: { id: id, status: 'working' }.to_json)
  end

  def check_polling(record, worker)
    dependency = { name: 'example.org/dep', requirement: 'v1.0.0', type: 'runtime' }
    manifest = { path: 'go.sum', ecosystem: 'go', kind: 'lockfile', dependencies: [dependency] }
    job = { id: SecureRandom.uuid }
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url })
      .to_return(body: job.merge(status: 'queued').to_json)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/#{job[:id]}").to_return(
      { body: job.merge(status: 'working').to_json },
      lambda do |_request|
        record.parse_dependencies_async
        { body: job.merge(status: 'complete', results: { manifests: [manifest] }).to_json }
      end
    )

    record.parse_dependencies_async
    2.times do |attempt|
      worker.perform_one
      assert_equal job[:id], record.reload.dependency_job_id
      delay = record.is_a?(Repository) && attempt.zero? ? 30.seconds : 10.minutes
      assert_in_delta delay.from_now.to_f, worker.jobs.sole.fetch("at"), 2
      record.parse_dependencies_async
      assert_equal 1, worker.jobs.size
    end

    worker.perform_one
    assert_nil record.reload.dependency_job_id
    assert_equal 'example.org/dep', record.manifests.sole.dependencies.sole.package_name
    assert_empty worker.jobs
  end
end
