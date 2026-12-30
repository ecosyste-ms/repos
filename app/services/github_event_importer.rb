class GithubEventImporter
  BATCH_SIZE = 1_000

  def initialize(host, source:)
    @host = host
    @source = source
  end

  def process(events, enqueue: false, limit: nil)
    names = {}
    releases = Set.new
    count = 0
    events.each do |event|
      next unless event.is_a?(Hash) && relevant?(event)

      next unless event['repo'].is_a?(Hash)

      name = event['repo']['name']
      next unless name.is_a?(String) && name.match?(%r{\A[\w.-]+/[\w.-]+\z})

      key = name.downcase
      names[key] ||= name
      releases.add(key) if event['type'] == 'ReleaseEvent'
      count += 1
      break if limit && count >= limit
    end

    # Finish validating the gzip stream before submitting any jobs.
    process_repositories(names, releases, enqueue: enqueue)
  end

  def relevant?(event)
    case event['type']
    when 'PushEvent', 'ReleaseEvent'
      true
    when 'PublicEvent'
      @source == :opendigger
    when 'CreateEvent'
      @source == :opendigger && event['payload'].is_a?(Hash) && event['payload']['ref_type'] == 'repository'
    end
  end

  def process_repositories(names, releases, enqueue:)
    stats = { repositories_processed: names.size, repositories_with_releases: releases.size,
              recent: 0, stale: 0, unknown: 0, removed: 0, ping_jobs: 0, tag_jobs: 0 }
    stats[:pings_enqueued] = stats[:tags_enqueued] = 0 if enqueue
    cutoff = Repository::SYNC_FRESHNESS.ago
    names.each_slice(BATCH_SIZE) do |batch|
      records = @host.repositories.where('lower(full_name) IN (?)', batch.map(&:first))
        .pluck(:full_name, :id, :last_synced_at, :status).index_by { |row| row.first.downcase }
      tags = []
      pings = []
      batch.each do |key, name|
        _, id, synced, status = records[key]
        if id && status != 'Removed'
          tags << [id] if releases.include?(key)
          if synced && synced > cutoff
            stats[:recent] += 1
            next
          end
          stats[:stale] += 1
        else
          stats[id ? :removed : :unknown] += 1
        end
        pings << (@source == :opendigger ? ['GitHub', name, false, 'opendigger'] : ['GitHub', name])
      end
      stats[:ping_jobs] += pings.size
      stats[:tag_jobs] += tags.size
      next unless enqueue

      stats[:tags_enqueued] += push('DownloadTagsWorker', 'default', tags)
      stats[:pings_enqueued] += push('PingWorker', 'ping', pings)
    end
    stats
  end

  def push(worker, queue, args)
    return 0 if args.empty?

    Sidekiq::Client.push_bulk('class' => worker, 'queue' => queue, 'args' => args).compact.size
  end
end
