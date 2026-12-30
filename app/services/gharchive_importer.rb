class GharchiveImporter
  attr_reader :import_stats

  def initialize(host = nil)
    @host = host
    @import_stats = { repositories_processed: 0, repositories_with_releases: 0 }
  end

  def import_hour(date, hour, skip_if_imported: true)
    return true if skip_if_imported && Import.already_imported?(date, hour)

    @host ||= Host.find_or_create_by!(name: 'GitHub')
    @import_stats = importer.process(download(date, hour), enqueue: true)
    Import.create_from_import(date, hour, @import_stats)
    Rails.logger.info "[GHArchive] Import completed for #{date} hour #{hour}: #{@import_stats}"
    true
  rescue StandardError => e
    Rails.logger.error "[GHArchive] Import failed for #{date} hour #{hour}: #{e.message}"
    Import.record_failure(date, hour, e.message)
    false
  end

  def import_date_range(start_date, end_date)
    (start_date..end_date).each do |date|
      24.times { |hour| import_hour(date, hour) }
    end
  end

  def preview_hour(date, hour, limit: nil)
    importer.process(download(date, hour), limit: limit)
  end

  def preview(io)
    importer.process(GithubEventArchive.from_file(io))
  end

  def importer
    GithubEventImporter.new(@host || Host.find_by!(name: 'GitHub'), source: :gharchive)
  end

  def download(date, hour)
    GithubEventArchive.download(URI("https://data.gharchive.org/#{Import.filename_for(date, hour)}"))
  end
end
