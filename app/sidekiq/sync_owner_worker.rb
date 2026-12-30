class SyncOwnerWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  sidekiq_options lock: :until_executed, lock_expiration: 1.day.to_i

  def perform(host_id, login, source = nil)
    Host.find_by_id(host_id)&.sync_owner(login, crawl: source != 'opendigger')
  end
end