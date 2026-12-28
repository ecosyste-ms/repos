class PackagePings
  PENDING = "repositories:#{Rails.env}:package_pings"
  SENDING = "#{PENDING}:sending"

  def self.enqueue(id)
    REDIS.sadd(PENDING, id) if id
  end

  def self.flush
    # Keep pings received during delivery separate, even for the same repository.
    REDIS.renamenx(PENDING, SENDING) if REDIS.exists?(PENDING)
    connection = Repository.ecosystem_connection(PACKAGES_DOMAIN)
    30.times do
      ids = REDIS.srandmember(SENDING, 100)
      break if ids.empty?

      repositories = Repository.where(id: ids).select(:id, :host_id, :full_name).includes(:host).map do |repo|
        { repository_id: repo.id, repository_url: repo.html_url }
      end
      deliver(connection, repositories) unless repositories.empty?
      REDIS.srem(SENDING, ids)
    end
  end

  def self.deliver(connection, repositories)
    response = connection.post('/api/v1/packages/bulk_ping') do |request|
      request.headers['Content-Type'] = 'application/json'
      request.body = { repositories: repositories }.to_json
      request.options.open_timeout = 3
      request.options.timeout = 15
    end
    raise "Packages rejected repository pings (HTTP #{response.status})" unless response.status == 200 && JSON.parse(response.body) == { 'message' => 'pong' }
  end
end
