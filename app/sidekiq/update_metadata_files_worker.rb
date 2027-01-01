class UpdateMetadataFilesWorker
  include Sidekiq::Worker
  include GithubRateLimitRetry
  sidekiq_options lock: :until_executed, lock_expiration: 1.day.to_i

  def perform(repo_id, paths = nil, pushed_at = nil)
    repo = Repository.find_by_id(repo_id)
    return unless repo

    return if pushed_at && pushed_at != repo.pushed_at&.iso8601(6)

    if pushed_at && repo.usable_metadata_paths?(paths)
      repo.update_metadata_files(paths)
    else
      repo.update_metadata_files
    end
  end
end
