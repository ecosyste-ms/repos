require 'test_helper'

class PingWorkerTest < ActiveSupport::TestCase
  setup do
    @unique_jobs_enabled = SidekiqUniqueJobs.config.enabled
    SidekiqUniqueJobs.config.enabled = false
    @host = create(:github_host)
    [SyncRepositoryWorker, UpdateRepositoryWorker].each(&:clear)
  end

  teardown do
    [SyncRepositoryWorker, UpdateRepositoryWorker].each(&:clear)
    SidekiqUniqueJobs.config.enabled = @unique_jobs_enabled
  end

  should 'update a repository found by its current name' do
    repository = create(:repository, host: @host, full_name: 'owner/repo', last_synced_at: 2.weeks.ago)

    PingWorker.new.perform(@host.name, 'Owner/Repo')

    assert_equal [[repository.id, false]], UpdateRepositoryWorker.jobs.map { |job| job['args'] }
    assert_empty SyncRepositoryWorker.jobs
  end

  should 'skip recent pings and repository syncs without scheduling another update' do
    repository = create(:github_repository, host: @host)
    Hosts::Github.any_instance.expects(:update_from_host).never

    [3.hours.ago, 3.days.ago].each do |time|
      repository.update_column(:last_synced_at, time)
      PingWorker.new.perform(@host.name, repository.full_name)
      SyncRepositoryWorker.new.perform(@host.id, repository.full_name)
      UpdateRepositoryWorker.new.perform(repository.id)
    end

    assert_empty SyncRepositoryWorker.jobs
    assert_empty UpdateRepositoryWorker.jobs
  end

  should 'refresh a recently synced repository when forced' do
    repository = create(:github_repository, host: @host, last_synced_at: 1.hour.ago, fork: true)
    Repository.any_instance.stubs(:sync_commit_stats_async)
    PingWorker.new.perform(@host.name, repository.full_name, true)
    assert_equal [[repository.id, true]], UpdateRepositoryWorker.jobs.map { |job| job['args'] }
    Hosts::Github.any_instance.expects(:update_from_host).with(repository)
    UpdateRepositoryWorker.new.perform(repository.id, true)
  end

  should 'sync the pinged name when it only matches a previous name' do
    repository = create(:repository, host: @host, full_name: 'owner/repo', last_synced_at: 2.weeks.ago)
    repository.update!(full_name: 'owner/renamed')

    PingWorker.new.perform(@host.name, 'owner/repo')

    assert_equal [[@host.id, 'owner/repo']], SyncRepositoryWorker.jobs.map { |job| job['args'] }
    assert_empty UpdateRepositoryWorker.jobs
  end
end
