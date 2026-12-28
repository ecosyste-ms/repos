require 'test_helper'

class GitlabDeferralTest < ActiveSupport::TestCase
  setup do
    SidekiqUniqueJobs.config.stubs(:lock_prefix).returns("deferral:#{SecureRandom.uuid}")
    REDIS.del(GitlabRateLimit::SLOT_KEY)
    SyncInactiveRepositoryWorker.clear
    Sidekiq::Testing.server_middleware do |chain|
      chain.add GitlabDeferral
      chain.add SidekiqUniqueJobs::Middleware::Server
    end
  end

  teardown do
    Sidekiq::Testing.server_middleware do |chain|
      chain.remove GitlabDeferral
      chain.remove SidekiqUniqueJobs::Middleware::Server
    end
    REDIS.del(GitlabRateLimit::SLOT_KEY)
    SyncInactiveRepositoryWorker.clear
  end

  test 'forced refreshes respect the pause without waiting for inactive syncs' do
    repo = create(:repository, host: create(:gitlab_host), last_synced_at: 1.hour.ago)
    UpdateRepositoryWorker.clear
    GitlabRateLimit.reserve(197_389, delay: 3600)
    Hosts::Gitlab.any_instance.expects(:update_from_host).raises(GitlabRateLimit::Deferred.new('gitlab.com', 3600))

    freeze_time do
      repo.sync_async(true)
      UpdateRepositoryWorker.perform_one

      job = UpdateRepositoryWorker.jobs.sole
      assert_equal 'critical', job['queue']
      assert_includes 3600...(3600 + GitlabRateLimit::JITTER), job.fetch('at') - Time.now.to_f
    end
  ensure
    UpdateRepositoryWorker.clear
  end

  test 'deferred jobs share the inactive sweep schedule' do
    repo = create(:repository, host: create(:gitlab_host), last_synced_at: 2.weeks.ago)
    start = GitlabRateLimit.reserve(1000, delay: 3600)
    Hosts::Gitlab.any_instance.expects(:update_from_host).raises(GitlabRateLimit::Deferred.new('gitlab.com', 3600))

    SyncInactiveRepositoryWorker.perform_async(repo.id)
    SyncInactiveRepositoryWorker.perform_one

    assert_in_delta start + 250, SyncInactiveRepositoryWorker.jobs.sole.fetch('at'), 0.1
  end

  test 'a local pause preserves the job and its lock without spending retries' do
    repo = create(:repository, host: create(:gitlab_host), last_synced_at: 2.weeks.ago)
    worker = SyncInactiveRepositoryWorker
    jid = worker.perform_async(repo.id)
    worker.jobs.sole['retry_count'] = 24
    Hosts::Gitlab.any_instance.expects(:update_from_host).raises(GitlabRateLimit::Deferred.new('gitlab.com', 3600))
    started = Time.now.to_f
    worker.perform_one

    scheduled = worker.jobs.sole
    assert_equal jid, scheduled['jid']
    assert_equal 24, scheduled['retry_count']
    assert_equal [repo.id], scheduled['args']
    assert_operator scheduled.fetch('at'), :>=, started + 3600
    assert_not worker.perform_async(repo.id)

    Hosts::Gitlab.any_instance.expects(:update_from_host).once
    worker.perform_one
    assert_empty worker.jobs
    assert worker.perform_async(repo.id)
  end
end
