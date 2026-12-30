class PingWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  sidekiq_options queue: :ping, lock: :until_executed, lock_expiration: 1.day.to_i

  def perform(host_name, full_name, force = false, source = nil)
    host = Host.find_by_name(host_name)
    return unless host
    repository = host.find_repository(full_name.downcase, previous_names: false)
    if repository
      return if !force && repository.recently_synced?

      repository.sync_async(force)
      repository.sync_commit_stats_async if force
      repository.sync_extra_details_async if !repository.fork? && repository.files_changed?
    elsif source == 'opendigger'
      SyncRepositoryWorker.perform_async(host.id, full_name, source)
    else
      host.sync_repository_async(full_name)
    end
  end
end
