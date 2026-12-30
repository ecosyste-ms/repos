class ParseTagDependenciesWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  include DependencyPollScheduling
  sidekiq_options queue: 'dependencies', lock: :until_executed, lock_ttl: 1.day.to_i

  def perform(tag_id)
    Tag.includes(:manifests).find_by_id(tag_id)&.parse_dependencies { @poll_args = [tag_id] }
  end
end
