class Release < ApplicationRecord
  belongs_to :repository
  belongs_to :tag, optional: true

  def self.sortable_columns
    {
      'id' => 'releases.id',
      'name' => 'releases.name',
      'tag_name' => 'releases.tag_name',
      'published_at' => 'releases.published_at',
      'created_at' => 'releases.created_at',
      'updated_at' => 'releases.updated_at',
      'last_synced_at' => 'releases.last_synced_at',
    }
  end

  def self.update_assets(assets_by_id, now)
    assets_by_id.each_slice(50) do |batch|
      binds = [now]
      # Bind JSON directly because json_each rejects escaped null characters in asset labels.
      values = batch.map do |id, assets|
        binds.push(id, assets.to_json)
        "($#{binds.size - 1}::bigint, $#{binds.size}::json)"
      end
      sql = <<~SQL
        UPDATE releases SET assets = changes.assets, last_synced_at = $1, updated_at = $1
        FROM (VALUES #{values.join(", ")}) AS changes(id, assets)
        WHERE releases.id = changes.id
      SQL
      with_connection { |conn| conn.exec_update(sql, "Release.update_assets", binds) }
    end
  end

  def self.backfill_immutability(repository_names:, block_size: 1_000, after_name: nil)
    raise ArgumentError, 'block_size must be greater than zero' unless block_size.positive?

    host = Host.find_by_name('GitHub')
    return [0, 0, 0, after_name, 0] unless host

    names = repository_names.compact.uniq.sort_by(&:downcase)
    names = names.drop_while { |name| name.downcase <= after_name.downcase } if after_name.present?
    processed = 0
    repositories_synced = 0
    repositories_missing = 0
    repositories_failed = 0
    last_name = after_name

    names.each do |name|
      sync_error = nil
      repository = host.find_repository(name)
      if repository
        needs_backfill = false
        repository.releases.select(:immutable).each_row(block_size: block_size, until: true) do |row|
          needs_backfill = row['immutable'].nil?
        end

        if needs_backfill
          begin
            repository.download_releases
            repositories_synced += 1
          rescue Octokit::ServerError, Faraday::TimeoutError, Faraday::ConnectionFailed, Net::OpenTimeout, Socket::ResolutionError => error
            repositories_failed += 1
            sync_error = error
          end
        end
      else
        repositories_missing += 1
      end

      processed += 1
      last_name = name
      if block_given? && (sync_error || processed == 1 || (processed % 100).zero?)
        yield(processed, repositories_synced, repositories_missing, last_name, repositories_failed, sync_error)
      end
    end

    [processed, repositories_synced, repositories_missing, last_name, repositories_failed]
  end

  def to_s
    name
  end

  def to_param
    tag_name
  end

  def download_url
    repository.host.download_url(repository, tag_name, 'tag')
  end

  def html_url
    repository.host.tag_url(repository, tag_name)
  end

  def related_tag
    tag || repository.tags.find_by(name: tag_name)
  end

  def semantic_version
    @semantic_version ||= begin
    Semantic::Version.new(clean_number)
    rescue ArgumentError
      nil
    end
  end

  def parsed_number
    @parsed_number ||= semantic_version || number
  end

  def clean_number
    @clean_number ||= begin
      cleaned = SemanticRange.clean(number) || number
      cleaned.gsub(/(\.|^)0+([1-9]\d*)/, '\1\2') # Remove leading zeros
    end
  end

  def number
    tag_name
  end

  def <=>(other)
    if parsed_number.is_a?(String) || other.parsed_number.is_a?(String)
      other.number <=> number
    else
      other.parsed_number <=> parsed_number
    end
  end
end
