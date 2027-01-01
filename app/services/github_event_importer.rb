class GithubEventImporter
  BATCH_SIZE = 1_000

  def initialize(host, source:)
    @host = host
    @source = source
  end

  def process(events, enqueue: false, limit: nil)
    names = {}
    github_ids = {}
    releases = Set.new
    tag_checks = Set.new
    count = 0
    events.each do |event|
      next unless event.is_a?(Hash) && event['repo'].is_a?(Hash)

      signal = event_signal(event)
      next unless signal

      name = event['repo']['name']
      next unless name.is_a?(String) && name.match?(%r{\A[\w.-]+/[\w.-]+\z})

      key = name.downcase
      names[key] ||= name
      if @source == :opendigger
        uuid = event['repo']['id']&.to_s
        github_ids[key] = github_ids.fetch(key, uuid) == uuid ? uuid : nil
      end
      releases.add(key) if signal == :release
      tag_checks.add(key) if signal == :release || signal == :tag
      count += 1
      break if limit && count >= limit
    end

    # Finish validating the gzip stream before submitting any jobs.
    process_repositories(names, tag_checks, github_ids, enqueue: enqueue).merge(repositories_with_releases: releases.size)
  end

  def event_signal(event)
    case event['type']
    when 'PushEvent'
      :activity
    when 'ReleaseEvent'
      :release
    when 'PublicEvent'
      :activity if @source == :opendigger
    when 'CreateEvent'
      return unless event['payload'].is_a?(Hash)

      type = event['payload']['ref_type']
      return :tag if type == 'tag'
      :activity if @source == :opendigger && type == 'repository'
    end
  end

  def process_repositories(names, tag_checks, github_ids, enqueue:)
    stats = { repositories_processed: names.size,
              recent: 0, stale: 0, unknown: 0, removed: 0, ping_jobs: 0, tag_jobs: 0 }
    stats[:pings_enqueued] = stats[:tags_enqueued] = 0 if enqueue
    cutoff = Repository::SYNC_FRESHNESS.ago
    requested_at = Time.current.iso8601(6)
    tag_ids = []
    names.each_slice(BATCH_SIZE) do |batch|
      records = @host.repositories.where('lower(full_name) IN (?)', batch.map(&:first))
        .pluck(:full_name, :id, :last_synced_at, :status).index_by { |row| row.first.downcase }
      if @source == :opendigger
        unknown_ids = batch.filter_map { |key, _| github_ids[key] unless records.key?(key) }
        forks = OpenDiggerImporter.unindexed_forks(@host, unknown_ids)
      end
      pings = []
      batch.each do |key, name|
        _, id, synced, status = records[key]
        if id && status != 'Removed'
          tag_ids << id if tag_checks.include?(key)
          if synced && synced > cutoff
            stats[:recent] += 1
            next
          end
          stats[:stale] += 1
        else
          stats[id ? :removed : :unknown] += 1
          next if !id && forks&.include?(github_ids[key])
        end
        pings << (@source == :opendigger ? ['GitHub', name, false, 'opendigger'] : ['GitHub', name])
      end
      stats[:ping_jobs] += pings.size
      stats[:pings_enqueued] += push('PingWorker', 'ping', pings) if enqueue
    end
    tags = tag_ids.sort.each_slice(Hosts::Github::TAG_BATCH_SIZE).map { |ids| [ids, nil, requested_at] }
    stats[:tag_jobs] = tags.size
    stats[:tags_enqueued] = push('DownloadGithubTagsWorker', 'tags', tags, at: tag_schedule(tags.size)) if enqueue
    stats
  end

  def tag_schedule(count)
    return if count < 2

    start = Time.now.to_f
    interval = [3.seconds.to_f, 1.hour.to_f / count].min
    Array.new(count) { |i| start + i * interval }
  end

  def push(worker, queue, args, at: nil)
    return 0 if args.empty?

    Sidekiq::Client.push_bulk('class' => worker, 'queue' => queue, 'args' => args, 'at' => at).compact.size
  end
end
