require "sidekiq/api"

class ImportantDependencyRefresh
  SCAN_SIZE = 500
  MAX_BATCH = 100

  def self.run(group:, before:, limit: MAX_BATCH, enqueue: false)
    raise ArgumentError, "Invalid batch size" unless limit.between?(1, MAX_BATCH)
    raise ArgumentError, "Invalid importance group" unless RepositoryImportance::SYNC_BATCHES.key?(group)
    raise ArgumentError, "BEFORE must be in the past" if before >= Time.current

    key = "repositories:dependency_refresh:#{group}:#{before.to_i}"
    cursor = REDIS.get(key)
    return { group: group, before: before, complete: true, queued: [] } if cursor == "done"

    if enqueue
      queue = Sidekiq::Queue.new("dependencies")
      return { paused: true } if queue.size >= 2_000 || queue.latency >= 10.minutes
    end

    ids = RepositoryImportance.sync_ids(group, cursor: cursor.to_i, limit: SCAN_SIZE)
    with_files = Manifest.where(repository_id: ids, tag_id: nil).select(:repository_id)
    candidates = Repository.visible_for_listing.where(id: ids).where(id: with_files)
      .where("repositories.dependencies_parsed_at IS NULL OR repositories.dependencies_parsed_at < ?", before)
      .order("repositories.id").limit(limit).pluck(:id)

    next_cursor = if candidates.size == limit
      candidates.last
    elsif ids.size == SCAN_SIZE
      ids.last
    end

    queued = []
    if enqueue
      queued = candidates.select { |id| ParseDependenciesWorker.perform_async(id, true) }
      REDIS.set(key, next_cursor || "done")
    end
    { group: group, before: before, cursor: cursor.to_i, next_cursor: next_cursor, complete: next_cursor.nil?,
      candidates: candidates, queued: queued, not_queued: enqueue ? candidates - queued : [] }
  end
end
