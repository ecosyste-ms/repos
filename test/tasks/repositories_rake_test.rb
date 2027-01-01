require 'test_helper'
require 'rake'

class RepositoriesRakeTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('repositories:sync_inactive')
  end

  { 'sync_recently_active' => :sync_recently_changed_repos_async, 'crawl' => :crawl_repositories_async }.each do |task, method|
    test "#{task} continues after a GitLab 429 or local pause" do
      blocked = create(:gitlab_host)
      paused = create(:host, kind: 'gitlab', url: 'https://gitlab.example.org')
      other = create(:github_host)
      Host.expects(:order).with('RANDOM()').returns([blocked, paused, other])
      other.expects(method).once
      stub_request(:get, %r{https://gitlab.com/api/v4/projects}).to_return(status: 429, body: '{}')
      REDIS.del('gitlab_rate_limit:test:gitlab.com', 'gitlab_rate_limit:test:gitlab.com:requests')
      REDIS.set('gitlab_rate_limit:test:gitlab.example.org', '1', ex: 60)

      Rake::Task["repositories:#{task}"].execute
      assert_requested :get, %r{https://gitlab.com/api/v4/projects}, times: 1
    ensure
      REDIS.del('gitlab_rate_limit:test:gitlab.com', 'gitlab_rate_limit:test:gitlab.com:requests',
                'gitlab_rate_limit:test:gitlab.example.org')
    end
  end

  { 'critical' => 'default', 'interesting' => 'critical' }.each do |group, blocked_queue|
    test "important sync queues #{group} while #{blocked_queue} is ten minutes behind" do
      repository = create(:github_repository, private: false, last_synced_at: 8.days.ago)
      queue = group == 'critical' ? 'critical' : 'default'
      Sidekiq::Queue.expects(:new).with("tags").returns(stub(latency: 600.0))
      Sidekiq::Queue.expects(:new).with(blocked_queue).returns(stub(latency: 600.0))
      Sidekiq::Queue.expects(:new).with(queue).returns(stub(latency: 0))
      SidekiqUniqueJobs.config.stubs(:enabled).returns(false)
      SyncImportantRepositoryWorker.clear
      CronLock.expects(:acquire).yields
      key = "repositories:importance_sync:#{group}"
      REDIS.expects(:get).with(key).returns('0')
      ClickhouseClient.expects(:from_env).returns(stub(query: [{ "repository_id" => repository.id }]))
      REDIS.expects(:set).with(key, 0)

      Rake::Task['repositories:sync_important'].execute

      assert_equal [[queue, [repository.id, group]]], SyncImportantRepositoryWorker.jobs.pluck('queue', 'args')
    ensure
      SyncImportantRepositoryWorker.clear
    end
  end

  test 'important sync queues both groups when the default queue is large but moving' do
    Sidekiq::Queue.expects(:new).with("tags").returns(stub(latency: 600.0))
    Sidekiq::Queue.expects(:new).with('critical').returns(stub(latency: 0))
    Sidekiq::Queue.expects(:new).with('default').returns(stub(size: 13_000, latency: 123.0))
    RepositoryImportance.expects(:enqueue_sync_batch).with('critical')
    RepositoryImportance.expects(:enqueue_sync_batch).with('interesting')
    Rake::Task['repositories:sync_important'].execute
  end

  test 'sync_inactive queues a batch when the default queue has capacity' do
    CronLock.expects(:acquire).with('repositories:sync_inactive', ttl: 20.minutes).yields
    Sidekiq::Queue.stubs(:new).with('default').returns(stub(size: 0))
    Sidekiq::Queue.stubs(:new).with('gitlab').returns(stub(size: 1000))
    Repository.expects(:enqueue_inactive_sync_batch).once
    Repository.expects(:enqueue_pending_gitlab_syncs).never

    Rake::Task['repositories:sync_inactive'].execute
  end

  test 'sync_inactive drains pending GitLab IDs even when default is full' do
    CronLock.expects(:acquire).with('repositories:sync_inactive', ttl: 20.minutes).yields
    Sidekiq::Queue.stubs(:new).with('default').returns(stub(size: 10_000))
    Sidekiq::Queue.stubs(:new).with('gitlab').returns(stub(size: 0))
    Repository.expects(:enqueue_inactive_sync_batch).never
    Repository.expects(:enqueue_pending_gitlab_syncs).once

    Rake::Task['repositories:sync_inactive'].execute
  end
end
