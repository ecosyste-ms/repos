require "test_helper"
require "rake"

class ImportantDependencyRefreshTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("dependencies:refresh_important")
    @task = Rake::Task["dependencies:refresh_important"]
    @env = ENV.slice("GROUP", "BEFORE", "LIMIT", "ENQUEUE", "DEPENDENCY_CLEANUP_INTERVAL")
    ENV.delete("DEPENDENCY_CLEANUP_INTERVAL")
    ENV.delete("ENQUEUE")
    ENV.delete("GROUP")
    ENV["BEFORE"] = 1.day.ago.iso8601
    ENV["LIMIT"] = "1"
    cutoff = Time.iso8601(ENV.fetch("BEFORE")).to_i
    @key = "repositories:dependency_refresh:critical:#{cutoff}"
    @other = "repositories:dependency_refresh:interesting:#{cutoff}"
    REDIS.del(DependencyCleanupStatus::LATEST, @key, @other, "#{@key}:stats", "#{@other}:stats", "#{@key}:pending", "#{@other}:pending")
    SidekiqUniqueJobs.config.stubs(:lock_prefix).returns("refresh:#{SecureRandom.uuid}")
    ImportantDependencyRefreshWorker.clear
    ParseDependenciesWorker.clear
    Sidekiq::Queue.stubs(:new).with("dependencies").returns(stub(size: 0, latency: 0))
  end

  teardown do
    %w[GROUP BEFORE LIMIT ENQUEUE DEPENDENCY_CLEANUP_INTERVAL].each { |key| ENV[key] = @env[key] }
    REDIS.del(DependencyCleanupStatus::LATEST, @key, @other, "#{@key}:stats", "#{@other}:stats", "#{@key}:pending", "#{@other}:pending")
    ParseDependenciesWorker.clear
  end

  def report
    JSON.parse(capture_io { @task.execute }.first.lines.find { |line| line.start_with?("{") })
  end

  test "preview and enqueue target only visible stale manifests, including forks with old jobs" do
    hidden = create(:repository, private: true)
    recent = create(:repository, private: false, dependencies_parsed_at: Time.current)
    empty = create(:repository, private: false)
    fork = create(:repository, private: false, fork: true, dependency_job_id: "stale", dependencies_parsed_at: 1.month.ago)
    [hidden, recent, fork].each { |r| create(:manifest, repository: r) }
    ids = [hidden, recent, empty, fork].map(&:id)
    RepositoryImportance.expects(:sync_ids).with("critical", cursor: 0, limit: 500).twice.returns(ids)
    assert_equal [fork.id], report["candidates"]
    assert_nil REDIS.get(@key)
    assert_empty ParseDependenciesWorker.jobs

    ENV["ENQUEUE"] = "1"
    assert_equal [fork.id], report["queued"]
    assert_equal [[fork.id, true]], ParseDependenciesWorker.jobs.pluck("args")
    assert_equal fork.id.to_s, REDIS.get(@key)
    assert_nil REDIS.get(@other)
  end

  test "other interesting repositories have a separate cursor and report duplicate jobs" do
    record = create(:repository, private: false)
    create(:manifest, repository: record)
    ParseDependenciesWorker.perform_async(record.id, true)
    REDIS.set(@other, record.id - 1)
    ENV.update("ENQUEUE" => "1", "GROUP" => "interesting", "LIMIT" => "10")
    RepositoryImportance.expects(:sync_ids).with("interesting", cursor: record.id - 1, limit: 500).returns([record.id])
    assert_equal [record.id], report["not_queued"]
    assert report["complete"]
    assert_nil REDIS.get(@key)
    assert_equal 1, ParseDependenciesWorker.jobs.size
  end

  test "a completed pass cannot replace a job that is still polling" do
    record = create(:github_repository, private: false)
    create(:manifest, repository: record)
    ENV.update("ENQUEUE" => "1", "LIMIT" => "100")
    RepositoryImportance.expects(:sync_ids).once.returns([record.id])
    assert_equal [record.id], report["queued"]
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url })
      .to_return(body: { status: "queued", id: "pending" }.to_json)
    Sidekiq::Testing.server_middleware { |chain| chain.add SidekiqUniqueJobs::Middleware::Server }
    ParseDependenciesWorker.perform_one
    assert report["complete"]
    assert_equal [[record.id, false, "pending"]], ParseDependenciesWorker.jobs.pluck("args")
  ensure
    Sidekiq::Testing.server_middleware { |chain| chain.remove SidekiqUniqueJobs::Middleware::Server }
  end

  test "cleanup resumes critical first, skips completed parses and stops after other interesting repositories" do
    critical, recent, other = create_list(:repository, 3, host: create(:github_host), private: false)
    [critical, recent, other].each { |repo| create(:manifest, repository: repo) }
    recent.update_column(:dependencies_parsed_at, Time.current)
    REDIS.set(@key, critical.id - 1)
    RepositoryImportance.expects(:sync_ids).with("critical", cursor: critical.id - 1, limit: 500).returns([critical.id, recent.id])
    RepositoryImportance.expects(:sync_ids).with("interesting", cursor: 0, limit: 500).returns([other.id])
    Sidekiq::Testing.server_middleware { |chain| chain.add SidekiqUniqueJobs::Middleware::Server }

    task = Rake::Task["dependencies:cleanup_important"]
    task.execute
    ClickhouseClient.stubs(:from_env).returns(stub(query: [{ "remaining" => "1" }]))
    assert_equal %w[scheduled waiting], cleanup_status.pluck("scan")
    freeze_time do
      ImportantDependencyRefreshWorker.perform_one
      assert_equal 40.seconds.from_now.to_f, ImportantDependencyRefreshWorker.jobs.sole.fetch("at")
    end
    assert_equal %w[finished scheduled], cleanup_status.pluck("scan")
    assert_equal [[critical.id, true]], ParseDependenciesWorker.jobs.pluck("args")
    assert_equal "done", REDIS.get(@key)
    assert_nil REDIS.get(@other)
    ImportantDependencyRefreshWorker.perform_one
    assert_equal [[critical.id, true], [other.id, true]], ParseDependenciesWorker.jobs.pluck("args")
    assert_equal "done", REDIS.get(@other)
    assert_empty ImportantDependencyRefreshWorker.jobs
    assert_equal %w[finished finished], cleanup_status.pluck("scan")

    task.execute
    ImportantDependencyRefreshWorker.drain
    assert_equal 2, ParseDependenciesWorker.jobs.size
  ensure
    Sidekiq::Testing.server_middleware { |chain| chain.remove SidekiqUniqueJobs::Middleware::Server }
  end

  test "automatic cleanup retries the same cutoff and cursor after queue pressure" do
    REDIS.set(@key, 123)
    Sidekiq::Queue.stubs(:new).with("dependencies").returns(stub(size: 2000, latency: 0))
    RepositoryImportance.expects(:sync_ids).never
    Sidekiq::Testing.server_middleware { |chain| chain.add SidekiqUniqueJobs::Middleware::Server }
    Rake::Task["dependencies:cleanup_important"].execute
    ENV["DEPENDENCY_CLEANUP_INTERVAL"] = "90"
    freeze_time do
      ImportantDependencyRefreshWorker.perform_one
      assert_equal 90.seconds.from_now.to_f, ImportantDependencyRefreshWorker.jobs.sole.fetch("at")
    end
    job = ImportantDependencyRefreshWorker.jobs.sole
    assert_equal [Time.iso8601(ENV.fetch("BEFORE")).to_i, "critical"], job["args"]
    assert_equal "123", REDIS.get(@key)
    ClickhouseClient.stubs(:from_env).returns(stub(query: [{ "remaining" => "42" }]))
    assert_equal ["paused", 0, 42], cleanup_status.first.values_at("scan", "scanned", "remaining_to_scan")
  ensure
    Sidekiq::Testing.server_middleware { |chain| chain.remove SidekiqUniqueJobs::Middleware::Server }
    ImportantDependencyRefreshWorker.clear
  end

  test "invalid cleanup intervals use the default delay" do
    ImportantDependencyRefresh.stubs(:run).returns(paused: true)
    freeze_time do
      %w[0 -1 invalid].each do |value|
        ENV["DEPENDENCY_CLEANUP_INTERVAL"] = value
        ImportantDependencyRefreshWorker.new.perform(1.day.ago.to_i, "interesting")
        assert_equal 40.seconds.from_now.to_f, ImportantDependencyRefreshWorker.jobs.sole.fetch("at")
        ImportantDependencyRefreshWorker.clear
      end
    end
  end

  def cleanup_status
    lines = capture_io { Rake::Task["dependencies:cleanup_status"].execute }.first.lines
    lines.grep(/^\{/).map { |line| JSON.parse(line) }
  end

  test "status counts only the scanned prefix and distinguishes successful parses from queued work" do
    records = create_list(:repository, 2, host: create(:github_host), private: false)
    records.each { |repo| create(:manifest, repository: repo) }
    first, second = records.map(&:id)
    RepositoryImportance.expects(:sync_ids).with("critical", cursor: 0, limit: 500).returns([first, second])
    RepositoryImportance.expects(:sync_ids).with("critical", cursor: first, limit: 500).returns([second])
    client = stub
    ClickhouseClient.stubs(:from_env).returns(client)
    client.stubs(:query).returns([{ "remaining" => "1" }])
    Rake::Task["dependencies:cleanup_important"].execute
    ENV["ENQUEUE"] = "1"
    report
    progress = cleanup_status.first
    assert_equal ["running", 1, 1, 1, 0, 1], progress.values_at("scan", "scanned", "remaining_to_scan", "queued", "confirmed", "unconfirmed")
    travel 11.minutes do
      assert_equal "stalled", cleanup_status.first["scan"]
    end

    ENV["LIMIT"] = "100"
    report
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: records.first.download_url })
      .to_return(body: { status: "complete", results: { manifests: [] } }.to_json)
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: records.last.download_url })
      .to_return(body: { status: "error" }.to_json)
    ParseDependenciesWorker.drain
    progress = cleanup_status.first
    assert_equal ["finished", 2, 0, 2, 1, 1], progress.values_at("scan", "scanned", "remaining_to_scan", "queued", "confirmed", "unconfirmed")
    assert_equal progress, cleanup_status.first
  ensure
    ImportantDependencyRefreshWorker.clear
  end

  test "a future cutoff cannot start a pass" do
    ENV["BEFORE"] = 1.day.from_now.iso8601
    assert_raises(ArgumentError) { report }
  end

  test "queue pressure pauses before reading candidates or moving the cursor" do
    ENV["ENQUEUE"] = "1"
    REDIS.set(@key, 123)
    Sidekiq::Queue.stubs(:new).with("dependencies").returns(stub(size: 5, latency: 601))
    RepositoryImportance.expects(:sync_ids).never
    assert report["paused"]
    assert_equal "123", REDIS.get(@key)
  end
end
