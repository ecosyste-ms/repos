class SyncRepositoryWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  sidekiq_options lock: :until_executed, lock_expiration: 1.day.to_i

  def perform(host_id, full_name, source = nil)
    Host.find_by_id(host_id)&.sync_repository(full_name, allow_new_forks: source != 'opendigger')
  end
end