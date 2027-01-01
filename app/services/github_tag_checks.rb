class GithubTagChecks
  PENDING = "repositories:#{Rails.env}:github_tag_checks"
  MAX_BATCHES = 60
  INTERVAL = 1.month

  def self.enqueue(id)
    REDIS.sadd(PENDING, id)
  end

  def self.flush
    capacity = MAX_BATCHES - Sidekiq::Queue.new('tags').size
    return unless capacity.positive?

    size = Hosts::Github::TAG_BATCH_SIZE
    cutoff = INTERVAL.ago.iso8601(6)
    REDIS.srandmember(PENDING, capacity * size).each_slice(size) do |ids|
      break unless DownloadGithubTagsWorker.perform_async(ids.map(&:to_i), nil, cutoff)

      REDIS.srem(PENDING, ids)
    end
  end
end
