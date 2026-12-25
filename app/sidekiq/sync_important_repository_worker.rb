class SyncImportantRepositoryWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  sidekiq_options queue: :default, lock: :until_executed, lock_expiration: 1.day.to_i

  def perform(repository_id, group)
    RepositoryImportance.due_for_sync(group).find_by(id: repository_id)&.sync(force: true)
  end
end
