require "sidekiq/api"

class ImportantDependencyRefresh
  SCAN_SIZE = 500
  MAX_BATCH = 100

  def self.run(group:, before:, limit: MAX_BATCH, enqueue: false)
    raise ArgumentError, "Invalid batch size" unless limit.between?(1, MAX_BATCH)
    raise ArgumentError, "Invalid importance group" unless RepositoryImportance::SYNC_BATCHES.key?(group)
    raise ArgumentError, "BEFORE must be in the past" if before >= Time.current

    progress = DependencyCleanupStatus.new(group, before.to_i)
    cursor = REDIS.get(progress.key)
    return { group: group, before: before, complete: true, queued: [] } if cursor == "done"

    if enqueue
      queue = Sidekiq::Queue.new("dependencies")
      if queue.size >= 2_000 || queue.latency >= 10.minutes
        progress.pause
        return { paused: true }
      end
      progress.verify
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
      # A full candidate batch can stop partway through the ClickHouse page.
      scanned = next_cursor ? ids.count { |id| id <= next_cursor } : ids.size
      progress.record(next_cursor, scanned, queued)
    end
    { group: group, before: before, cursor: cursor.to_i, next_cursor: next_cursor, complete: next_cursor.nil?,
      candidates: candidates, queued: queued, not_queued: enqueue ? candidates - queued : [] }
  end
end
