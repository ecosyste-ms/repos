class DownloadGithubTagsWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  sidekiq_options queue: 'tags', lock: :until_executed, lock_expiration: 1.day.to_i

  def perform(ids, group = nil)
    scope = group ? RepositoryImportance.due_for_tags(group) : Repository.joins(:host)
    repositories = scope.where(id: ids)
      .where("lower(hosts.kind) = 'github'").preload(:host).to_a
    return if repositories.empty?

    repositories.first.host.host_instance.download_tag_batch(repositories) do |repo|
      if group
        DownloadTagsWorker.perform_async(repo.id, group)
      else
        repo.download_tags_async
      end
    end
  end
end
