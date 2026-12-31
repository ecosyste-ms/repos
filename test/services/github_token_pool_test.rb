require "test_helper"

class GithubTokenPoolTest < ActiveSupport::TestCase
  setup do
    @redis = mock("redis")
    @pool = GithubTokenPool.new(redis: @redis, buffer: 100, now: -> { 1_000 })
  end

  def headers(hash)
    Faraday::Utils::Headers.new(hash)
  end

  test "returns nil when there are no tokens" do
    @redis.expects(:srandmember).returns([])
    assert_nil @pool.fetch_from_set("tokens")
  end

  test "random selection checks only the sample while a token is available" do
    @redis.expects(:srandmember).with("tokens", 4).returns(%w[a b c d])
    @redis.expects(:exists?).returns(false)
    @redis.expects(:mget).with(*%w[a b c d].map { |t| @pool.token_pause_key(t) }).returns(["1", nil, "1", "1"])
    assert_equal "b", @pool.fetch_from_set("tokens")
  end

  test "a paused sample checks the rest of the pool" do
    @redis.expects(:srandmember).returns(%w[a b c d])
    @redis.expects(:exists?).returns(false)
    @redis.expects(:smembers).with("tokens").returns(%w[a b c d e])
    @redis.expects(:mget).twice.returns(["1"] * 4, ["1"] * 4 + [nil])
    assert_equal "e", @pool.fetch_from_set("tokens")
  end

  test "a shrinking pool can still contain an available token outside the sample" do
    @redis.expects(:srandmember).returns(%w[a b c d])
    @redis.expects(:exists?).returns(false)
    @redis.expects(:smembers).returns(%w[b c d e])
    @redis.expects(:mget).twice.returns(["1"] * 4, ["1", "1", "1", nil])
    assert_equal "e", @pool.fetch_from_set("tokens")
  end

  test "an empty reload returns no token without checking removed members" do
    @redis.expects(:srandmember).returns(%w[a b c d])
    @redis.expects(:exists?).returns(false)
    @redis.expects(:mget).returns(["1"] * 4)
    @redis.expects(:smembers).returns([])
    assert_nil @pool.fetch_from_set("tokens")
  end

  test "a global pause stops selection before trying other tokens" do
    @redis.expects(:srandmember).returns(%w[a b c d])
    @redis.expects(:exists?).with(GithubTokenPool::GLOBAL_PAUSE_KEY).returns(true)
    @redis.expects(:ttl).returns(17)
    error = assert_raises(GithubRateLimitUnavailable) { @pool.fetch_from_set("tokens") }
    assert_equal 17, error.retry_after
  end

  test "selects from tokens that are not paused" do
    tokens = ["paused-token", "available-token"]
    keys = tokens.map { |token| @pool.token_pause_key(token) }
    @redis.expects(:exists?).with(GithubTokenPool::GLOBAL_PAUSE_KEY).returns(false)
    @redis.expects(:mget).with(*keys).returns(["1", nil])

    @redis.expects(:srandmember).returns(tokens)
    assert_equal "available-token", @pool.fetch_from_set("tokens")
  end

  test "raises with the shortest retry time when every token is paused" do
    tokens = ["first-token", "second-token"]
    keys = tokens.map { |token| @pool.token_pause_key(token) }
    @redis.expects(:exists?).with(GithubTokenPool::GLOBAL_PAUSE_KEY).returns(false)
    @redis.expects(:mget).with(*keys).returns(["1", "1"])
    @redis.expects(:ttl).with(keys.first).returns(45)
    @redis.expects(:ttl).with(keys.second).returns(20)

    @redis.expects(:srandmember).returns(tokens)
    error = assert_raises(GithubRateLimitUnavailable) { @pool.fetch_from_set("tokens") }

    assert_equal 20, error.retry_after
  end

  test "an available preferred token needs only its own pause check" do
    key = @pool.token_pause_key("b")
    @redis.expects(:smembers).returns(%w[a b c])
    @redis.expects(:exists?).with(GithubTokenPool::GLOBAL_PAUSE_KEY).returns(false)
    @redis.expects(:exists?).with(key).returns(false)
    assert_equal "b", @pool.fetch_from_set("tokens", preferred_key: key)
  end

  test "a removed preferred token falls back to an available member" do
    @redis.expects(:smembers).returns(["a"])
    @redis.expects(:exists?).with(GithubTokenPool::GLOBAL_PAUSE_KEY).returns(false)
    @redis.expects(:mget).with(@pool.token_pause_key("a")).returns([nil])
    assert_equal "a", @pool.fetch_from_set("tokens", preferred_key: @pool.token_pause_key("b"))
  end

  test "retry delay includes tokens outside the paused sample" do
    @redis.expects(:srandmember).returns(%w[a b c d])
    @redis.expects(:exists?).returns(false)
    @redis.expects(:smembers).returns(%w[a b c d e])
    @redis.expects(:mget).twice.returns(["1"] * 4, ["1"] * 5)
    @redis.expects(:ttl).times(5).returns(30, 40, 50, 60, 10)
    error = assert_raises(GithubRateLimitUnavailable) { @pool.fetch_from_set("tokens") }
    assert_equal 10, error.retry_after
  end

  test "pauses a token when its remaining quota reaches the buffer" do
    key = @pool.token_pause_key("token")
    @redis.expects(:set).with(key, "1", ex: 200)

    @pool.record_response(
      request_headers: headers("Authorization" => "token token"),
      response_headers: headers("X-RateLimit-Limit" => "5000", "X-RateLimit-Remaining" => "100", "X-RateLimit-Reset" => "1200"),
      status: 200,
      body: ""
    )
  end

  test "leaves a token available while its remaining quota is above the buffer" do
    @redis.expects(:set).never

    @pool.record_response(
      request_headers: headers("Authorization" => "token token"),
      response_headers: headers("X-RateLimit-Limit" => "5000", "X-RateLimit-Remaining" => "101", "X-RateLimit-Reset" => "1200"),
      status: 200,
      body: ""
    )
  end

  test "ignores rate limit resources whose limit is below the buffer" do
    @redis.expects(:set).never

    @pool.record_response(
      request_headers: headers("Authorization" => "token token"),
      response_headers: headers("X-RateLimit-Limit" => "30", "X-RateLimit-Remaining" => "29", "X-RateLimit-Reset" => "1200"),
      status: 200,
      body: ""
    )
  end

  test "pauses the whole pool for a secondary limit response" do
    @redis.expects(:set).with(GithubTokenPool::GLOBAL_PAUSE_KEY, "1", ex: 90)

    @pool.record_response(
      request_headers: headers("Authorization" => "Bearer token"),
      response_headers: headers("Retry-After" => "90", "X-RateLimit-Remaining" => "4000"),
      status: 429,
      body: '{"message":"You have exceeded a secondary rate limit."}'
    )
  end

  test "uses a one minute pause when a secondary limit has no retry header" do
    @redis.expects(:set).with(GithubTokenPool::GLOBAL_PAUSE_KEY, "1", ex: 60)

    @pool.record_response(
      request_headers: headers("Authorization" => "token token"),
      response_headers: headers({}),
      status: 403,
      body: '{"message":"You have exceeded a secondary rate limit."}'
    )
  end

  test "middleware records completed responses" do
    pool = mock("pool")
    middleware = GithubRateLimitMiddleware.new(mock("app"), pool: pool)
    env = OpenStruct.new(
      request_headers: {"Authorization" => "token token"},
      response_headers: {"x-ratelimit-remaining" => "99"},
      status: 200,
      body: "{}"
    )
    pool.expects(:record_response).with(
      request_headers: env.request_headers,
      response_headers: env.response_headers,
      status: env.status,
      body: env.body
    )

    middleware.on_complete(env)
  end
end
