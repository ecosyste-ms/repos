class DependencyCleanupStatus
  LATEST = "repositories:dependency_refresh:latest"

  def initialize(group, cutoff)
    @group = group
    @cutoff = cutoff
    @key = "repositories:dependency_refresh:#{group}:#{cutoff}"
    @stats = "#{@key}:stats"
    @pending = "#{@key}:pending"
  end

  attr_reader :key

  def record(cursor, scanned, queued)
    REDIS.multi do |redis|
      redis.set(@key, cursor || "done")
      redis.hincrby(@stats, "scanned", scanned)
      redis.hincrby(@stats, "queued", queued.size)
      redis.hset(@stats, "state", cursor ? "running" : "finished", "last_activity", Time.current.utc.iso8601)
      redis.sadd(@pending, queued) if queued.any?
    end
  end

  def start
    REDIS.hsetnx(@stats, "state", "scheduled")
    REDIS.hsetnx(@stats, "last_activity", Time.current.utc.iso8601)
  end

  def pause
    REDIS.hset(@stats, "state", "paused", "last_activity", Time.current.utc.iso8601)
  end

  def verify(ids = REDIS.srandmember(@pending, 500))
    return if ids.empty?

    parsed = Repository.where(id: ids, dependencies_parsed_at: Time.at(@cutoff)..).pluck(:id)
    REDIS.srem(@pending, parsed) if parsed.any?
  end

  def report
    REDIS.sscan_each(@pending).each_slice(500) { |ids| verify(ids) }
    cursor, stats, unconfirmed = REDIS.multi do |redis|
      redis.get(@key)
      redis.hgetall(@stats)
      redis.scard(@pending)
    end
    queued = stats["queued"].to_i
    state = cursor == "done" ? "finished" : stats.fetch("state", "waiting")
    activity = stats["last_activity"]
    state = "stalled" if activity && state != "finished" && Time.iso8601(activity) < 10.minutes.ago
    remaining = cursor == "done" ? 0 : remaining_ids(cursor.to_i)
    { group: @group, scan: state, scanned: stats["scanned"].to_i, remaining_to_scan: remaining,
      queued: queued, confirmed: queued - unconfirmed, unconfirmed: unconfirmed, last_activity: activity }
  end

  def remaining_ids(cursor)
    row = ClickhouseClient.from_env.query(<<~SQL, cursor: cursor).first
      SELECT count() AS remaining
      FROM repos_importance.repository_importance
      WHERE #{@group == "critical" ? "critical" : "interesting AND NOT critical"}
        AND repository_id > {cursor:Int64}
    SQL
    Integer(row.fetch("remaining"))
  end
end
