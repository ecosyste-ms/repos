class ParseDependenciesWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  include DependencyPollScheduling
  sidekiq_options queue: 'dependencies', lock: :until_executed, lock_ttl: 1.day.to_i

  def perform(repository_id, fresh = false, expected_job = nil)
    repository = Repository.includes(:manifests).find_by_id(repository_id)
    return unless repository
    return if expected_job && repository.dependency_job_id != expected_job

    repository.parse_dependencies(fresh: fresh) do |delay|
      @poll_args = repository.dependency_parse_args
      @poll_delay = delay
    end
  end
end
