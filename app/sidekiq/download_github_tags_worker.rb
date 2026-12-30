class DownloadGithubTagsWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  sidekiq_options queue: 'tags', lock: :until_executed, lock_expiration: 1.day.to_i

  def perform(ids, group)
    repositories = RepositoryImportance.due_for_tags(group).where(id: ids)
      .where("lower(hosts.kind) = 'github'").preload(:host).to_a
    return if repositories.empty?

    repositories.first.host.host_instance.download_tag_batch(repositories) do |repo|
      DownloadTagsWorker.perform_async(repo.id, group)
    end
  end
end
