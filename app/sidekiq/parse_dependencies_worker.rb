class ParseDependenciesWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  include DependencyPollScheduling
  sidekiq_options queue: 'dependencies', lock: :until_executed, lock_ttl: 1.day.to_i

  def perform(repository_id, fresh = false)
    Repository.includes(:manifests).find_by_id(repository_id)&.parse_dependencies(fresh: fresh) do |delay|
      @poll_id = repository_id
      @poll_delay = delay
    end
  end
end
