class GithubReleaseSignal
  def self.key(repository)
    "github:releases:#{repository.id}:#{repository.uuid}"
  end

  def self.from_rest(releases)
    return if releases.empty? || releases.any? { |release| !release.created_at }

    newest = releases.max_by(&:created_at)
    return unless newest.id && newest.published_at && newest.updated_at

    [releases.size, newest.id, newest.published_at.utc.iso8601, newest.updated_at.utc.iso8601]
  end

  def self.unchanged?(repository, releases)
    node = releases&.dig(:nodes, 0)
    return false unless node && releases[:totalCount].is_a?(Integer) && releases[:totalCount].positive?

    signal = [releases[:totalCount], node[:databaseId], node[:publishedAt], node[:updatedAt]]
    signal.all?(&:present?) && Rails.cache.read(key(repository)) == signal
  rescue StandardError
    false
  end

  def self.store(repository, signal)
    Repository.current_transaction.after_commit do
      if signal
        Rails.cache.write(key(repository), signal, expires_in: 1.week)
      else
        Rails.cache.delete(key(repository))
      end
    rescue StandardError
      nil
    end
  end
end
