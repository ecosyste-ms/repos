class DownloadGithubTagsWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  sidekiq_options queue: 'tags', lock: :until_executed, lock_expiration: 1.day.to_i

  def perform(ids, group)
    repositories = RepositoryImportance.due_for_tags(group).where(id: ids)
      .where("lower(hosts.kind) = 'github'").preload(:host).to_a
    return if repositories.empty?

    response = repositories.first.host.host_instance.fetch_tag_pages(repositories)
    repositories.each do |repo|
      key = "r#{repo.id}"
      page = response.dig(:data, key.to_sym)
      if !page&.dig(:refs, :nodes).is_a?(Array) || response[:errors]&.any? { |error| error[:path].blank? || error[:path].first == key }
        DownloadTagsWorker.perform_async(repo.id, group)
        next
      end

      repo.download_tags { { data: { repository: page } } }
    end
  end
end
