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
end
