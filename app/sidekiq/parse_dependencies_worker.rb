class ParseDependenciesWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  sidekiq_options queue: 'dependencies', lock: :until_executed, lock_ttl: 1.day.to_i

  def perform(repository_id)
    Repository.includes(:manifests).find_by_id(repository_id)&.parse_dependencies { @poll_id = repository_id }
  end

  def after_unlock
    self.class.perform_in(10.minutes, @poll_id) if @poll_id
  end
end