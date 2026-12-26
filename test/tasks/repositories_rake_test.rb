require 'test_helper'
require 'rake'

class RepositoriesRakeTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('repositories:sync_inactive')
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
