class GithubTagChecks
  PENDING = "repositories:#{Rails.env}:github_tag_checks"
  MAX_BATCHES = 60
  INTERVAL = 1.month

  def self.enqueue(id)
    REDIS.sadd(PENDING, id)
  end

  def self.flush
    queue = Sidekiq::Queue.new('tags')
    capacity = MAX_BATCHES - queue.size
    return unless capacity.positive?

    size = Hosts::Github::TAG_BATCH_SIZE
    cutoff = INTERVAL.ago.iso8601(6)
    REDIS.srandmember(PENDING, capacity * size).each_slice(size) do |ids|
      break if queue.size >= MAX_BATCHES || REDIS.exists?(GithubTokenPool::GLOBAL_PAUSE_KEY)
      break unless DownloadGithubTagsWorker.perform_async(ids.map(&:to_i), nil, cutoff)

      REDIS.srem(PENDING, ids)
    end
  ensure
    pending = REDIS.scard(PENDING)
    Rails.logger.info("repositories:flush_tag_checks pending=#{pending}") if pending.positive?
  end
end
