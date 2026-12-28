class PackagePings
  PENDING = "repositories:#{Rails.env}:package_pings"
  SENDING = "#{PENDING}:sending"

  def self.enqueue(id)
    REDIS.sadd(PENDING, id) if id
  end

  def self.flush
    connection = Repository.ecosystem_connection(PACKAGES_DOMAIN)
    promoted = false
    30.times do
      ids = REDIS.srandmember(SENDING, 100)
      if ids.empty?
        # Drain retries first, then take one snapshot of new pings per run.
        break if promoted || !REDIS.exists?(PENDING)

        REDIS.renamenx(PENDING, SENDING)
        promoted = true
        ids = REDIS.srandmember(SENDING, 100)
      end

      repositories = Repository.where(id: ids).select(:id, :host_id, :full_name).includes(:host).map do |repo|
        { repository_id: repo.id, repository_url: repo.html_url }
      end
      deliver(connection, repositories) unless repositories.empty?
      REDIS.srem(SENDING, ids)
    end
  ensure
    sending = REDIS.scard(SENDING)
    pending = REDIS.scard(PENDING)
    Rails.logger.info("packages:flush_pings sending=#{sending} pending=#{pending}") if sending + pending > 0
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
