class OpenDiggerImporter
  def initialize(time)
    @hour = time.getutc.beginning_of_hour
  end

  def filename
    Import.filename_for(@hour.to_date, @hour.hour)
  end

  def import
    key = "opendigger:imported:#{filename}"
    return { skipped: filename } if REDIS.exists?(key)

    stats = process(enqueue: true)
    REDIS.set(key, '1', ex: 7.days.to_i)
    stats
  end

  def preview
    process(enqueue: false)
  end

  def process(enqueue:)
    uri = URI("https://gharchive.open-digger.net/#{filename}")
    importer = GithubEventImporter.new(Host.find_by!(name: 'GitHub'), source: :opendigger)
    importer.process(GithubEventArchive.download(uri), enqueue: enqueue).merge(filename: filename)
  end
end
