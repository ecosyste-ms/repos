class GitlabDeferral
  include Sidekiq::ServerMiddleware

  def call(_worker, job, _queue)
    yield
  rescue GitlabRateLimit::Deferred => error
    rescheduled = job.dup
    at = if error.host == 'gitlab.com' && job['queue'] != 'critical'
      rescheduled['queue'] = 'gitlab' if job['class'] == 'SyncInactiveRepositoryWorker'
      GitlabRateLimit.reserve(1, delay: error.retry_after)
    else
      Time.now.to_f + error.retry_after + rand(GitlabRateLimit::JITTER)
    end
    rescheduled['at'] = at
    moved = rescheduled['queue'] != job['queue']
    unless Sidekiq::Client.push(rescheduled)
      raise unless moved

      digest = SidekiqUniqueJobs::LockDigest.call(rescheduled)
      raise if SidekiqUniqueJobs::Lock.new(digest).locked_jids.empty?
    end

    # UntilExecuted keeps the original queue's lock on exceptions.
    SidekiqUniqueJobs::Unlockable.unlock(job) if moved
  end
end
