class GitlabRateLimit
  WINDOW = 10
  LIMIT = 50
  DEFAULT_DELAY = 60
  MAX_DELAY = 24.hours.to_i
  JITTER = 5.minutes.to_i

  class Deferred < StandardError
    attr_reader :retry_after

    def initialize(host, retry_after)
      @retry_after = retry_after
      super("GitLab requests to #{host} paused for #{retry_after} seconds")
    end
  end

  class TooManyRequests < Gitlab::Error::TooManyRequests
    attr_reader :retry_after

    def initialize(response, retry_after)
      @retry_after = retry_after
      super(response)
    end
  end

  def initialize(endpoint)
    @host = URI.parse(endpoint).host.downcase
    @key = "gitlab_rate_limit:#{Rails.env}:#{@host}"
  end

  def request
    wait = wait_ms
    raise Deferred.new(@host, (wait / 1000.0).ceil) if wait.positive?

    response = yield
    return response unless response.status == 429

    delay = pause(retry_after(response.headers['retry-after'].to_s))
    raise TooManyRequests.new(response, delay)
  end

  def wait_ms
    return REDIS.pttl(@key) unless @host == 'gitlab.com'

    REDIS.eval(<<~LUA, keys: [@key, "#{@key}:requests"], argv: [WINDOW, LIMIT])
      local pause = redis.call('pttl', KEYS[1])
      if pause > 0 then return pause end
      local count = redis.call('incr', KEYS[2])
      if count == 1 then redis.call('expire', KEYS[2], ARGV[1]) end
      if count > tonumber(ARGV[2]) then return redis.call('pttl', KEYS[2]) end
      return 0
    LUA
  end

  def retry_after(value)
    seconds = value.match?(/\A\d+\z/) ? value.to_i : (Time.httpdate(value) - Time.current).ceil
    seconds.positive? ? [seconds, MAX_DELAY].min : DEFAULT_DELAY
  rescue ArgumentError
    DEFAULT_DELAY
  end

  def pause(seconds)
    # Concurrent responses must not shorten a longer pause.
    remaining = REDIS.eval(<<~LUA, keys: [@key], argv: [seconds])
      local ttl = redis.call('pttl', KEYS[1])
      if ttl >= tonumber(ARGV[1]) * 1000 then return ttl end
      redis.call('set', KEYS[1], '1', 'EX', ARGV[1])
      return tonumber(ARGV[1]) * 1000
    LUA
    (remaining / 1000.0).ceil
  end
end
