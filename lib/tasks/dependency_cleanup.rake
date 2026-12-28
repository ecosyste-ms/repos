require_relative "../cron_lock"

namespace :dependencies do
  desc "Preview suspect imports for REPOSITORY_IDS (comma-separated). ENQUEUE=1 requests a reparse"
  task reparse_suspects: :environment do
    ids = ENV.fetch("REPOSITORY_IDS").split(",").map { |id| Integer(id, 10) }.uniq
    raise ArgumentError, "Provide repository IDs" if ids.empty?

    enqueue = ENV["ENQUEUE"] == "1"
    missing = ids.to_set
    Repository.where(id: ids).find_each(batch_size: 100) do |repository|
      missing.delete(repository.id)
      matches = DependencyImportAudit.new(repository).matches
      action = if matches.empty?
        "clean"
      elsif repository.dependency_job_id.present?
        "in_progress"
      elsif matches.any? { |row| row[:has_sha] }
        "check_sha"
      elsif !enqueue
        "preview"
      elsif repository.parse_dependencies_async
        "queued"
      else
        "not_queued"
      end
      puts JSON.generate(repository_id: repository.id, action: action, manifests: matches)
    end

    missing.each do |id|
      puts JSON.generate(repository_id: id, action: "not_found", manifests: [])
    end
  end

  desc "Start or resume one dependency cleanup pass for critical then other interesting repositories"
  task cleanup_important: :environment do
    before = Time.iso8601(ENV.fetch("BEFORE"))
    raise ArgumentError, "BEFORE must be in the past" if before >= Time.current

    ImportantDependencyRefreshWorker.perform_async(before.to_i, "critical")
    DependencyCleanupStatus.new("critical", before.to_i).start
    REDIS.set(DependencyCleanupStatus::LATEST, before.to_i)
  end

  desc "Show scan progress and check recent successful dependency parses"
  task cleanup_status: :environment do
    cutoff = REDIS.get(DependencyCleanupStatus::LATEST)
    unless cutoff
      puts "No dependency cleanup started"
      next
    end

    puts "Dependency cleanup before #{Time.at(cutoff.to_i).utc.iso8601}"
    %w[critical interesting].each do |group|
      progress = DependencyCleanupStatus.new(group, cutoff.to_i)
      puts JSON.generate(progress.report)
    end
  end

  desc 'Preview one batch of important repositories with manifests. Reuse the same ISO 8601 BEFORE cutoff for each batch of a pass. Set ENQUEUE=1 to submit'
  task refresh_important: :environment do
    options = {
      group: ENV.fetch("GROUP", "critical"),
      before: Time.iso8601(ENV.fetch("BEFORE")),
      limit: Integer(ENV.fetch("LIMIT", "100")),
      enqueue: ENV["ENQUEUE"] == "1"
    }
    run = -> { puts JSON.generate(ImportantDependencyRefresh.run(**options)) }
    if options[:enqueue]
      CronLock.acquire("dependencies:refresh_important", ttl: 5.minutes, &run)
    else
      run.call
    end
  end
end
