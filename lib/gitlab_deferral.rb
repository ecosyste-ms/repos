class GitlabDeferral
  include Sidekiq::ServerMiddleware

  def call(_worker, job, _queue)
    yield
  rescue GitlabRateLimit::Deferred => error
    # UntilExecuted keeps the lock on exceptions. Its owner can requeue with the same JID.
    at = if error.host == 'gitlab.com' && job['queue'] != 'critical'
      GitlabRateLimit.reserve(1, delay: error.retry_after)
    else
      Time.now.to_f + error.retry_after + rand(GitlabRateLimit::JITTER)
    end
    raise unless Sidekiq::Client.push(job.merge("at" => at))
  end
end
