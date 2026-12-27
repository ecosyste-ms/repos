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

  test 'important sync leaves the cursor alone when the default queue is ten minutes behind' do
    Sidekiq::Queue.expects(:new).with('default').returns(stub(latency: 600.0))
    RepositoryImportance.expects(:enqueue_sync_batch).never
    Rake::Task['repositories:sync_important'].execute
  end

  test 'important sync queues both groups when the default queue is large but moving' do
    Sidekiq::Queue.expects(:new).with('default').returns(stub(size: 13_000, latency: 123.0))
    RepositoryImportance.expects(:enqueue_sync_batch).with('critical')
    RepositoryImportance.expects(:enqueue_sync_batch).with('interesting')
    Rake::Task['repositories:sync_important'].execute
  end

  test 'sync_inactive queues a batch when the default queue has capacity' do
    CronLock.expects(:acquire).with('repositories:sync_inactive', ttl: 20.minutes).yields
    Sidekiq::Queue.any_instance.stubs(:size).returns(0)
    Repository.expects(:enqueue_inactive_sync_batch).once

    Rake::Task['repositories:sync_inactive'].execute
  end

  test 'sync_inactive skips the batch when the default queue is full' do
    CronLock.expects(:acquire).with('repositories:sync_inactive', ttl: 20.minutes).yields
    Sidekiq::Queue.any_instance.stubs(:size).returns(10_000)
    Repository.expects(:enqueue_inactive_sync_batch).never

    Rake::Task['repositories:sync_inactive'].execute
  end
end
