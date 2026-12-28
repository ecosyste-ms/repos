require "test_helper"
require "rake"

class ImportantDependencyRefreshTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("dependencies:refresh_important")
    @task = Rake::Task["dependencies:refresh_important"]
    @env = ENV.slice("GROUP", "BEFORE", "LIMIT", "ENQUEUE")
    ENV.delete("ENQUEUE")
    ENV.delete("GROUP")
    ENV["BEFORE"] = 1.day.ago.iso8601
    ENV["LIMIT"] = "1"
    cutoff = Time.iso8601(ENV.fetch("BEFORE")).to_i
    @key = "repositories:dependency_refresh:critical:#{cutoff}"
    @other = "repositories:dependency_refresh:interesting:#{cutoff}"
    REDIS.del(@key, @other)
    SidekiqUniqueJobs.config.stubs(:lock_prefix).returns("refresh:#{SecureRandom.uuid}")
    ParseDependenciesWorker.clear
    Sidekiq::Queue.stubs(:new).with("dependencies").returns(stub(size: 0, latency: 0))
  end

  teardown do
    %w[GROUP BEFORE LIMIT ENQUEUE].each { |key| ENV[key] = @env[key] }
    REDIS.del(@key, @other)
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
    assert_equal [[record.id]], ParseDependenciesWorker.jobs.pluck("args")
  ensure
    Sidekiq::Testing.server_middleware { |chain| chain.remove SidekiqUniqueJobs::Middleware::Server }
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
