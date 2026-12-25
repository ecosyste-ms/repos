class ParseTagDependenciesWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  sidekiq_options queue: 'dependencies', lock: :until_executed, lock_ttl: 1.day.to_i

  def perform(tag_id)
    Tag.includes(:manifests).find_by_id(tag_id)&.parse_dependencies { @poll_id = tag_id }
  end

  def after_unlock
    self.class.perform_in(10.minutes, @poll_id) if @poll_id
  end
end