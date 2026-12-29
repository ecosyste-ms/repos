class ParseDependenciesWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  include DependencyPollScheduling
  sidekiq_options queue: 'dependencies', lock: :until_executed, lock_ttl: 1.day.to_i

  # A sweep poll shares the normal poll lock but must not block a fresh parse.
  def self.lock_args(args)
    args[1] ? args : args.first(1)
  end

  def perform(repository_id, fresh = false, poll_only = false)
    repository = Repository.includes(:manifests).find_by_id(repository_id)
    return unless repository
    return if poll_only && !repository.dependency_job_id

    repository.parse_dependencies(fresh: fresh) do |delay|
      @poll_id = repository_id
      @poll_delay = delay
    end
  end
end
