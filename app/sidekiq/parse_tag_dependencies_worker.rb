class ParseTagDependenciesWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  sidekiq_options queue: 'dependencies', lock: :until_and_while_executing, lock_ttl: 1.day.to_i,
                  on_conflict: { client: :log, server: :reschedule }

  def perform(tag_id)
    Tag.includes(:manifests).find_by_id(tag_id).try(:parse_dependencies)
  end
end