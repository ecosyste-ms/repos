class GithubRepositoryEtag
  def initialize(repository)
    @repository = repository
    @key = self.class.key(repository)
  end

  def select_token(token_set_key)
    entry = read
    pool = GithubTokenPool.new
    token = pool.fetch_from_set(token_set_key, preferred_key: entry&.dig(:token_key))
    return unless token

    @token_key = pool.token_pause_key(token)
    @etag = entry[:etag] if entry && entry[:token_key] == @token_key
    token
  end

  def headers
    return {} unless @etag

    count("conditional")
    { "If-None-Match" => @etag }
  end

  def modified
    count("modified") if @etag
  end

  def not_modified
    return unless @etag

    count("not_modified")
    # A newer sync may have replaced the metadata while the request was in flight.
    current = Repository.where(id: @repository.id, last_synced_at: @repository.last_synced_at, status: nil, private: false)
    synced_at = Time.current
    return unless current.update_all(last_synced_at: synced_at) == 1

    @repository.last_synced_at = synced_at
    @repository.clear_attribute_changes([:last_synced_at])
    store(@etag)
    true
  end

  def read
    entry = Rails.cache.read(@key)
    if entry.is_a?(Hash) && entry[:etag].is_a?(String) && entry[:etag].present? &&
       entry[:token_key].present? && entry[:synced_at] == @repository.last_synced_at&.iso8601(6)
      count("hit")
      entry
    else
      count("miss")
      nil
    end
  rescue StandardError
    count("read_error")
    nil
  end

  def store(etag)
    return if etag.blank?

    entry = { etag: etag, token_key: @token_key, synced_at: @repository.last_synced_at.iso8601(6) }
    Repository.current_transaction.after_commit do
      count("write_error") unless Rails.cache.write(@key, entry, expires_in: 14.days)
    rescue StandardError
      count("write_error")
    end
  end

  def count(result)
    Appsignal.increment_counter("github_repository_etag", 1, result: result)
  end

  def self.key(repo)
    "github:repository:#{repo.id}:#{repo.uuid}"
  end

  def self.renew(repositories, synced_at)
    return unless ENV["GITHUB_REPOSITORY_ETAGS_ENABLED"] == "true" && ENV["MEMCACHE_SERVERS"].present?

    stamps = repositories.to_h { |repo| [key(repo), repo.last_synced_at.iso8601(6)] }
    Repository.current_transaction.after_commit do
      entries = Rails.cache.read_multi(*stamps.keys)
      entries.select! { |key, entry| entry.is_a?(Hash) && entry[:synced_at] == stamps[key] }
      entries.transform_values! { |entry| entry.merge(synced_at: synced_at.iso8601(6)) }
      Rails.cache.write_multi(entries, expires_in: 14.days) if entries.any?
    rescue StandardError
      Appsignal.increment_counter("github_repository_etag", 1, result: "renew_error")
    end
  end
end
