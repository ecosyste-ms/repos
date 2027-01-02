# frozen_string_literal: true

require 'time'

# Faraday middleware for Codeberg
class CodebergRateLimitMiddleware < Faraday::Middleware
  RATE_LIMIT_STATUSES = [429, 503].freeze

  def initialize(app, host_id, pool: CodebergRateLimitPool.new)
    super(app)
    @host_id = host_id
    @pool = pool
  end

  def call(env)
    @pool.is_paused!(@host_id)

    @app.call(env).on_complete do |response_env|
      seconds = @pool.record_response(
        host_id: @host_id,
        status: response_env.status,
        response_headers: response_env.response_headers
      )
      if seconds && RATE_LIMIT_STATUSES.include?(response_env.status.to_i)
        raise CodebergRateLimitUnavailable.new(seconds, @host_id)
      end
    end
  end
end

# Raised when a Codeberg host is paused by a rate limit response.
class CodebergRateLimitUnavailable < StandardError
  attr_reader :retry_after

  def initialize(retry_after, host_id = nil)
    @retry_after = retry_after
    super("Host #{host_id} is rate limited, please retry in #{retry_after} seconds")
  end
end

# CodebergRateLimitPool handles the rate limit pausing based on the
# new rate limit headers: https://datatracker.ietf.org/doc/html/draft-ietf-httpapi-ratelimit-headers
class CodebergRateLimitPool
  DEFAULT_PAUSE = 60
  KEY_PREFIX = 'codeberg_rate_limit:'

  def initialize(redis: REDIS, buffer: 0, now: -> { Time.now.to_i })
    @redis = redis
    @buffer = buffer
    @now = now
  end

  # Raises CodebergRateLimitUnavailable before a request is sent if the host is paused.
  def is_paused!(host_id)
    return unless @redis.exists?(pause_key(host_id))

    raise CodebergRateLimitUnavailable.new(remaining_pause(host_id), host_id)
  end

  def record_response(host_id:, status:, response_headers:)
    seconds = pause_seconds(status.to_i, response_headers)
    return nil unless seconds

    pause(host_id, seconds)
    seconds
  end

  def pause(host_id, seconds)
    @redis.set(pause_key(host_id), '1', ex: seconds)
  end

  def pause_key(host_id)
    "#{KEY_PREFIX}#{host_id}"
  end

  def pause_seconds(status, headers)
    retry_for = retry_after(headers) if [429, 503].include?(status)
    return retry_for if retry_for
    return DEFAULT_PAUSE if status == 429

    pause_seconds_by_quota(headers)
  end

  def pause_seconds_by_quota(headers)
    ratelimit_header = headers['ratelimit']
    return nil if ratelimit_header.nil?

    parts = ratelimit_header.split(';')
    return nil unless parts.length == 3

    remaining = begin
      Integer(parts[1].split('=').last, 10)
    rescue StandardError
      nil
    end
    reset_after = begin
      Integer(parts[2].split('=').last, 10)
    rescue StandardError
      nil
    end
    return nil unless remaining && reset_after && remaining <= @buffer

    [reset_after, 1].max
  end

  def retry_after(headers)
    value = headers['retry-after'].to_s.strip
    return nil if value.empty?

    seconds = integer(value)
    return seconds.positive? ? seconds : nil if seconds

    delta = http_date_delta(value)
    delta if delta&.positive?
  end

  def http_date_delta(value)
    Time.httpdate(value).to_i - @now.call
  rescue ArgumentError
    nil
  end

  def integer(value)
    Integer(value.to_s, 10, exception: false)
  end

  def remaining_pause(host_id)
    ttl = @redis.ttl(pause_key(host_id))
    ttl.positive? ? ttl : DEFAULT_PAUSE
  end
end
