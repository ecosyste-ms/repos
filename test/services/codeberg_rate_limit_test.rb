# frozen_string_literal: true

require 'test_helper'
require 'time'

require_relative '../../app/services/codeberg_rate_limit_middleware'
require_relative '../../app/services/github_token_pool'
require_relative '../../app/sidekiq/github_rate_limit_retry'

module CodebergRateLimitHelpers
  NOW = Time.now.to_i

  def headers(hash = {})
    Faraday::Utils::Headers.new(hash)
  end

  def new_pool(redis: nil, buffer: 0)
    CodebergRateLimitPool.new(redis: redis, buffer: buffer, now: -> { NOW })
  end

  def build_connection(pool, host_id: 7)
    Faraday.new('https://codeberg.org', request: { timeout: 5 }) do |conn|
      conn.use CodebergRateLimitMiddleware, host_id, pool: pool
      conn.response :json
      conn.adapter Faraday.default_adapter
    end
  end
end

class CodebergRateLimitPoolTest < Minitest::Test
  include CodebergRateLimitHelpers

  def setup
    @redis = mock('redis')
    @pool = new_pool(redis: @redis)
  end

  def test_429_pauses_for_the_retry_after_seconds
    @redis.expects(:set).with(@pool.pause_key(7), '1', ex: 120)

    seconds = @pool.record_response(host_id: 7, status: 429, response_headers: headers('Retry-After' => '120'))
    assert_equal 120, seconds
  end

  def test_429_without_retry_after_uses_the_default_pause
    @redis.expects(:set).with(@pool.pause_key(7), '1', ex: 60)

    seconds = @pool.record_response(host_id: 7, status: 429, response_headers: headers({}))
    assert_equal CodebergRateLimitPool::DEFAULT_PAUSE, seconds
  end

  def test_429_accepts_an_http_date_retry_after
    @redis.expects(:set).with(@pool.pause_key(7), '1', ex: 90)

    date = Time.at(NOW + 90).httpdate
    seconds = @pool.record_response(host_id: 7, status: 429, response_headers: headers('Retry-After' => date))
    assert_equal 90, seconds
  end

  def test_429_ignores_zero_negative_and_garbage_retry_after_values
    ['0', '-5', 'invalid', 'Not a date', '  '].each do |value|
      @redis.expects(:set).with(@pool.pause_key(7), '1', ex: 60)

      seconds = @pool.record_response(host_id: 7, status: 429, response_headers: headers('Retry-After' => value))
      assert_equal CodebergRateLimitPool::DEFAULT_PAUSE, seconds,
                   "Retry-After #{value.inspect} should fall back to the default"
    end
  end

  def test_429_ignores_a_retry_after_date_already_in_the_past
    @redis.expects(:set).with(@pool.pause_key(7), '1', ex: 60)

    date = Time.at(NOW - 30).httpdate
    seconds = @pool.record_response(host_id: 7, status: 429, response_headers: headers('Retry-After' => date))
    assert_equal CodebergRateLimitPool::DEFAULT_PAUSE, seconds
  end

  def test_503_with_retry_after_pauses_for_that_long
    @redis.expects(:set).with(@pool.pause_key(7), '1', ex: 30)

    seconds = @pool.record_response(host_id: 7, status: 503, response_headers: headers('Retry-After' => '30'))
    assert_equal 30, seconds
  end

  def test_503_without_retry_after_is_not_a_rate_limit
    assert_nil @pool.record_response(host_id: 7, status: 503, response_headers: headers({}))
  end

  def test_404_with_retry_after_is_not_a_rate_limit
    assert_nil @pool.record_response(host_id: 7, status: 404, response_headers: headers('Retry-After' => '120'))
  end

  def test_403_with_retry_after_is_not_a_rate_limit
    assert_nil @pool.record_response(host_id: 7, status: 403, response_headers: headers('Retry-After' => '120'))
  end

  def test_200_without_rate_limit_headers_does_not_pause
    assert_nil @pool.record_response(host_id: 7, status: 200, response_headers: headers({}))
  end

  def test_quota_headers_pause_until_the_reset_time_once_the_buffer_is_reached
    @redis.expects(:set).with(@pool.pause_key(7), '1', ex: 300)

    pool = new_pool(redis: @redis, buffer: 0)
    seconds = pool.record_response(
      host_id: 7, status: 200,
      response_headers: headers('ratelimit-policy' => '"baseline";q=2000;w=600', 'ratelimit' => '"baseline";r=0;t=300')
    )
    assert_equal 300, seconds
  end

  def test_quota_headers_above_the_buffer_do_not_pause
    pool = new_pool(redis: @redis, buffer: 0)
    assert_nil pool.record_response(
      host_id: 7, status: 200,
      response_headers: headers('ratelimit-policy' => '"baseline";q=2000;w=600', 'ratelimit' => '"baseline";r=5;t=300')
    )
  end

  def test_quota_reset_zero_still_pauses_for_one_second
    @redis.expects(:set).with(@pool.pause_key(7), '1', ex: 1)

    pool = new_pool(redis: @redis, buffer: 0)
    seconds = pool.record_response(
      host_id: 7, status: 200,
      response_headers: headers('ratelimit-policy' => '"baseline";q=2000;w=600', 'ratelimit' => '"baseline";r=0;t=0')
    )
    assert_equal 1, seconds
  end

  def test_non_numeric_quota_headers_are_ignored
    assert_nil @pool.record_response(
      host_id: 7, status: 200,
      response_headers: headers('ratelimit-policy' => '"baseline";q=2000;w=600', 'ratelimit' => '"baseline";r=0;t=later')
    )
  end

  def test_check_raises_with_remaining_pause_when_host_is_paused
    @redis.expects(:ttl).with(@pool.pause_key(7)).returns(45)
    @redis.expects(:exists?).with(@pool.pause_key(7)).returns(true)

    error = assert_raises(CodebergRateLimitUnavailable) { @pool.is_paused!(7) }
    assert_equal 45, error.retry_after
  end

  def test_check_does_nothing_for_an_unpaused_host
    @redis.expects(:exists?).with(@pool.pause_key(7)).returns(false)

    @pool.is_paused!(7)
  end

  def test_pausing_one_host_does_not_affect_another
    @redis.expects(:set).with(@pool.pause_key(7), '1', ex: 120)
    @redis.expects(:exists?).with(@pool.pause_key(8)).returns(false)

    @pool.pause(7, 120)
    @pool.is_paused!(8)
  end
end

class CodebergRateLimitMiddlewareTest < Minitest::Test
  include CodebergRateLimitHelpers

  def setup
    @redis = mock('redis')
    @pool = new_pool(redis: @redis)
    @url = 'https://codeberg.org/api/v1/repos/search'
  end

  def test_429_raises_instead_of_returning_an_empty_body
    @redis.expects(:exists?).with(@pool.pause_key(7)).returns(true)
    @redis.expects(:ttl).with(@pool.pause_key(7)).returns(120)

    stub_request(:get, @url).to_return(status: 429, headers: { 'Retry-After' => '120' })
    error = assert_raises(CodebergRateLimitUnavailable) { build_connection(@pool).get('/api/v1/repos/search') }
    assert_equal 120, error.retry_after
  end

  def test_429_without_retry_after_raises_with_the_default_pause
    @redis.expects(:exists?).with(@pool.pause_key(7)).returns(true)
    @redis.expects(:ttl).with(@pool.pause_key(7)).returns(60)

    stub_request(:get, @url).to_return(status: 429, body: '')
    error = assert_raises(CodebergRateLimitUnavailable) { build_connection(@pool).get('/api/v1/repos/search') }
    assert_equal CodebergRateLimitPool::DEFAULT_PAUSE, error.retry_after
  end

  def test_no_request_is_sent_while_the_host_is_paused
    @redis.expects(:exists?).with(@pool.pause_key(7)).returns(true)
    @redis.expects(:set).with(@pool.pause_key(7), '1', ex: 90)
    @redis.expects(:ttl).with(@pool.pause_key(7)).returns(90)

    stub = stub_request(:get, @url).to_return(status: 200, body: '{}')
    @pool.pause(7, 90)
    error = assert_raises(CodebergRateLimitUnavailable) { build_connection(@pool).get('/api/v1/repos/search') }
    assert_equal 90, error.retry_after
    assert_not_requested stub
  end

  def test_second_call_after_a_429_is_refused_without_hitting_the_host
    stub = stub_request(:get, @url).to_return(status: 429, headers: { 'Retry-After' => '60' })
    conn = build_connection(@pool)

    @redis.expects(:set).with(@pool.pause_key(7), '1', ex: 60)
    @redis.expects(:exists?).with(@pool.pause_key(7)).returns(false)
    assert_raises(CodebergRateLimitUnavailable) { conn.get('/api/v1/repos/search') }

    @redis.expects(:exists?).with(@pool.pause_key(7)).returns(true)
    @redis.expects(:ttl).with(@pool.pause_key(7)).returns(60)
    assert_raises(CodebergRateLimitUnavailable) { conn.get('/api/v1/repos/search') }

    assert_requested stub, times: 1
  end

  def test_404_is_returned_to_the_caller_and_not_raised
    @redis.expects(:exists?).with(@pool.pause_key(7)).returns(false)

    stub_request(:get, 'https://codeberg.org/api/v1/repos/non/existent').to_return(status: 404, body: '{}')
    response = build_connection(@pool).get('/api/v1/repos/non/existent')
    assert_equal 404, response.status
  end

  def test_503_without_retry_after_is_returned_and_does_not_pause
    @redis.expects(:exists?).with(@pool.pause_key(7)).returns(false)

    stub_request(:get, @url).to_return(status: 503, body: '{}')
    response = build_connection(@pool).get('/api/v1/repos/search')
    assert_equal 503, response.status
  end

  def test_successful_response_is_parsed_and_does_not_pause
    @redis.expects(:exists?).with(@pool.pause_key(7)).returns(false)

    stub_request(:get, @url).to_return(status: 200, body: '{"data":[{"full_name":"a/b"}]}',
                                       headers: { 'Content-Type' => 'application/json' })
    response = build_connection(@pool).get('/api/v1/repos/search')
    assert_equal 'a/b', response.body['data'].first['full_name']
  end

  def test_a_pause_on_one_host_does_not_block_another_host
    @redis.expects(:exists?).with(@pool.pause_key(8)).returns(false)
    @redis.expects(:set).with(@pool.pause_key(7), '1', ex: 120)

    @pool.pause(7, 120)
    stub_request(:get, @url).to_return(status: 200, body: '{}', headers: { 'Content-Type' => 'application/json' })
    response = build_connection(@pool, host_id: 8).get('/api/v1/repos/search')
    assert_equal 200, response.status
  end
end
