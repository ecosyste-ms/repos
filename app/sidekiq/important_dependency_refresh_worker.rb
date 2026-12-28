require_relative "../../lib/cron_lock"

class ImportantDependencyRefreshWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  sidekiq_options queue: :dependencies, lock: :until_executing, lock_ttl: 1.day.to_i

  def perform(cutoff, group)
    CronLock.acquire("dependencies:refresh_important", ttl: 5.minutes) do
      result = ImportantDependencyRefresh.run(group: group, before: Time.at(cutoff).utc, enqueue: true)
      logger.info("Dependency cleanup #{group} cutoff=#{cutoff} paused=#{!!result[:paused]} queued=#{result[:queued]&.size} cursor=#{result[:next_cursor]}")
      if result[:complete]
        return if group == "interesting"
        group = "interesting"
        DependencyCleanupStatus.new(group, cutoff).start
      end
    end
    self.class.perform_in(1.minute, cutoff, group)
  end
end
