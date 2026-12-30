class DownloadTagsWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  sidekiq_options queue: 'tags', lock: :until_executed, lock_expiration: 1.day.to_i

  def perform(repository_id, group = nil)
    scope = group ? RepositoryImportance.due_for_tags(group) : Repository
    scope.find_by_id(repository_id)&.download_tags
  end
end