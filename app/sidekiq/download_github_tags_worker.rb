class DownloadGithubTagsWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  sidekiq_options queue: 'tags', lock: :until_executed, lock_expiration: 1.day.to_i

  def perform(ids, group = nil, requested_at = nil)
    scope = group ? RepositoryImportance.due_for_tags(group) : Repository.joins(:host)
    if requested_at
      scope = scope.where('repositories.tags_last_synced_at IS NULL OR repositories.tags_last_synced_at < ?', Time.iso8601(requested_at))
    end
    repositories = scope.where(id: ids)
      .where("lower(hosts.kind) = 'github'").preload(:host).to_a
    return if repositories.empty?

    repositories.first.host.host_instance.download_tag_batch(repositories, isolate_errors: group.nil?) do |repo, error|
      raise GithubRateLimitUnavailable.new(GithubTokenPool::DEFAULT_SECONDARY_PAUSE) if error == 'RATE_LIMITED'

      if group
        DownloadTagsWorker.perform_async(repo.id, group)
      else
        repo.download_tags_async
      end
    end
  end
end
