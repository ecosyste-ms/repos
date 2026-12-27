class GitlabDeferral
  include Sidekiq::ServerMiddleware

  def call(_worker, job, _queue)
    yield
  rescue GitlabRateLimit::Deferred => error
    # UntilExecuted keeps the lock on exceptions. Its owner can requeue with the same JID.
    at = Time.now.to_f + error.retry_after + rand(GitlabRateLimit::JITTER)
    raise unless Sidekiq::Client.push(job.merge("at" => at))
  end
end
