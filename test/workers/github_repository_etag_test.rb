require "test_helper"

class GithubRepositoryEtagTest < ActiveSupport::TestCase
  setup do
    @previous = ENV["GITHUB_REPOSITORY_ETAGS_ENABLED"]
    @servers = ENV["MEMCACHE_SERVERS"]
    ENV["MEMCACHE_SERVERS"] = "localhost:11211"
    ENV["GITHUB_REPOSITORY_ETAGS_ENABLED"] = "true"
    @cache = ActiveSupport::Cache::MemoryStore.new
    Rails.stubs(:cache).returns(@cache)
    @tokens = ["first-secret"]
    REDIS.stubs(:srandmember).with("github_tokens", GithubTokenPool::SAMPLE_SIZE).returns(@tokens)
    REDIS.stubs(:smembers).with("github_tokens").returns(@tokens)
    @repo = create(:github_repository, uuid: "123", private: false, etag: "public-field")
    @url = "https://api.github.com/repositories/123"
  end

  teardown do
    ENV["GITHUB_REPOSITORY_ETAGS_ENABLED"] = @previous
    ENV["MEMCACHE_SERVERS"] = @servers
  end

  def response(etag, **attributes)
    data = { id: 123, full_name: @repo.full_name, created_at: @repo.created_at.iso8601,
             private: false, owner: { login: @repo.owner }, description: "original" }
    { status: 200, headers: { "Content-Type" => "application/json", "ETag" => etag },
      body: data.merge(attributes).to_json }
  end

  def refresh
    UpdateRepositoryWorker.new.perform(@repo.id, true)
    @repo.reload
  end

  test "unchanged metadata renews freshness and the validator without pinging Packages" do
    stub_request(:get, @url).to_return(response('W/"abc"'))
    refresh
    original = @repo.attributes.except("last_synced_at")
    assert_equal "original", @repo.description
    assert_equal "public-field", @repo.etag
    @tokens << "other-secret"
    Repository.any_instance.expects(:ping_packages_async).never
    request = stub_request(:get, @url).with(headers: { "If-None-Match" => 'W/"abc"', "Authorization" => "token first-secret" })
                                      .to_return(status: 304, headers: { "ETag" => '"other"' })
    [8.days, 16.days].each do |interval|
      travel_to(interval.from_now) do
        refresh
        assert_equal Time.current, @repo.last_synced_at
        assert_equal original, @repo.attributes.except("last_synced_at")
      end
    end
    assert_requested request, times: 2
  end

  test "a changed response replaces both metadata and validator" do
    %w[miss modified not_modified].each do |result|
      Appsignal.expects(:increment_counter).with("github_repository_etag", 1, result: result)
    end
    %w[hit conditional].each do |result|
      Appsignal.expects(:increment_counter).with("github_repository_etag", 1, result: result).twice
    end
    stub_request(:get, @url).to_return(response('"one"'))
    refresh
    changed = stub_request(:get, @url).with(headers: { "If-None-Match" => '"one"' })
                                     .to_return(response('"two"', description: "changed"))
    refresh
    assert_requested changed
    assert_equal "changed", @repo.description
    unchanged = stub_request(:get, @url).with(headers: { "If-None-Match" => '"two"' }).to_return(status: 304)
    refresh
    assert_requested unchanged
  end

  test "a paused token falls back to a full request with the available token" do
    stub_request(:get, @url).to_return(response('"one"'))
    refresh
    @tokens << "second-secret"
    REDIS.stubs(:exists?).with(GithubTokenPool.new.token_pause_key("first-secret")).returns(true)
    REDIS.stubs(:exists?).with(GithubTokenPool::GLOBAL_PAUSE_KEY).returns(false)
    REDIS.stubs(:mget).returns(["1", nil])
    other = stub_request(:get, @url).with(headers: { "Authorization" => "token second-secret" })
                                    .to_return(response('"two"'))
    refresh
    assert_requested other
    assert_not_requested :get, @url, headers: { "If-None-Match" => '"one"' }
  end

  test "a late 304 cannot renew an older validator over a newer sync" do
    stub_request(:get, @url).to_return(response('"one"'))
    refresh
    newer = 1.minute.from_now.change(usec: 0)
    stub_request(:get, @url).with(headers: { "If-None-Match" => '"one"' }).to_return do
      @repo.update_columns(last_synced_at: newer, description: "newer")
      { status: 304 }
    end
    refresh
    assert_equal newer, @repo.last_synced_at
    assert_equal "newer", @repo.description
    refresh
    assert_requested :get, @url, headers: { "If-None-Match" => '"one"' }, times: 1
  end

  test "disabling conditional requests still refreshes an existing repository" do
    stub_request(:get, @url).to_return(response('"one"'), response('"two"', description: "updated"))
    refresh
    ENV.delete("GITHUB_REPOSITORY_ETAGS_ENABLED")
    refresh
    assert_equal "updated", @repo.description
    assert_not_requested :get, @url, headers: { "If-None-Match" => '"one"' }
  end

  test "a rolled back update does not publish its validator" do
    stub_request(:get, @url).to_return(response('"one"'))
    Repository.transaction(requires_new: true) do
      refresh
      raise ActiveRecord::Rollback
    end
    refresh
    assert_not_requested :get, @url, headers: { "If-None-Match" => '"one"' }
    assert_equal "original", @repo.description
  end

  test "a missing repository must be restored with a full response" do
    stub_request(:get, @url).to_return(response('"one"'), { status: 404 }, response('"one"'))
    refresh
    refresh
    assert_equal "Removed", @repo.status
    refresh
    assert_nil @repo.status
    assert_requested :get, @url, headers: { "If-None-Match" => '"one"' }, times: 1
  end

  test "an incomplete response cannot seed the cache" do
    stub_request(:get, @url).to_return(response('"bad"', created_at: nil), response('"ok"'))
    2.times { refresh }
    assert_not_requested :get, @url, headers: { "If-None-Match" => '"bad"' }
    assert_equal "original", @repo.description
  end

  test "cache failures do not block a sync" do
    @cache.stubs(:read).raises(IOError)
    @cache.stubs(:write).raises(IOError)
    stub_request(:get, @url).to_return(response('"one"'))
    refresh
    assert_equal "original", @repo.description
  end

  test "a failed Memcached write counts as an error even without an exception" do
    @cache.stubs(:write).returns(nil)
    Appsignal.stubs(:increment_counter)
    Appsignal.expects(:increment_counter).with("github_repository_etag", 1, result: "write_error")
    stub_request(:get, @url).to_return(response('"one"'))
    refresh
    assert_equal "original", @repo.description
  end

  test "no validators are stored without shared cache configuration" do
    ENV.delete("MEMCACHE_SERVERS")
    @cache.expects(:write).never
    stub_request(:get, @url).to_return(response('"one"'))
    refresh
    assert_equal "original", @repo.description
  end

  test "an unchanged 200 renews the validator and a 304 updates the loaded instance" do
    stub_request(:get, @url).to_return(response('"one"'), response('"two"'))
    refresh
    Repository.any_instance.expects(:ping_packages_async).never
    refresh
    previous = @repo.last_synced_at
    request = stub_request(:get, @url).with(headers: { "If-None-Match" => '"two"' }).to_return(status: 304)
    @repo.sync(force: true)
    assert_requested request
    assert_operator @repo.last_synced_at, :>, previous
    refute @repo.last_synced_at_changed?
    assert_equal @repo.last_synced_at, @repo.reload.last_synced_at
  end
end
