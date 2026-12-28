require 'test_helper'
require 'rake'

class PackagePingsTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('packages:flush_pings')
    @task = Rake::Task['packages:flush_pings']
    @host = create(:github_host)
    @url = "#{PACKAGES_DOMAIN}/api/v1/packages/bulk_ping"
    REDIS.del(PackagePings::PENDING, PackagePings::SENDING)
  end

  teardown do
    REDIS.del(PackagePings::PENDING, PackagePings::SENDING)
  end

  test 'sends the current URL once and retains updates made during delivery' do
    repo = create(:repository, host: @host)
    2.times { repo.ping_packages_async }
    repo.update_column(:full_name, 'org/renamed')
    body = { repositories: [{ repository_id: repo.id, repository_url: 'https://github.com/org/renamed' }] }
    ping = stub_request(:post, @url).with(body: body, headers: { 'Content-Type' => 'application/json', 'User-Agent' => /repos\.ecosyste\.ms/ })
      .to_return { repo.ping_packages_async; { body: '{"message":"pong"}' } }
      .then.to_return(body: '{"message":"pong"}')

    @task.execute
    assert_requested ping, times: 1
    2.times { @task.execute }
    assert_requested ping, times: 2
  end

  test 'retries unacknowledged pings and keeps newly queued repositories' do
    repo = create(:repository, host: @host)
    repo.ping_packages_async
    deliveries = []
    stub_request(:post, @url).with { |req| deliveries << JSON.parse(req.body)['repositories'].pluck('repository_id') }
      .to_return({ status: 503 }, { body: '{}' }, { body: '{"message":"pong"}' })

    assert_raises(RuntimeError) { @task.execute }
    other = create(:repository, host: @host)
    other.ping_packages_async
    assert_raises(RuntimeError) { @task.execute }
    @task.execute
    assert_equal [[repo.id], [repo.id], [repo.id], [other.id]], deliveries
  end

  test 'queues changes only after commit and ignores rollbacks' do
    repo = create(:repository, host: @host)
    Repository.transaction(requires_new: true) do
      repo.ping_packages_async
      raise ActiveRecord::Rollback
    end
    assert_empty REDIS.smembers(PackagePings::PENDING)

    Repository.transaction(requires_new: true) do
      repo.host.host_instance.stubs(:fetch_repository).returns(full_name: 'org/changed', created_at: repo.created_at)
      repo.sync(force: true)
      assert_empty REDIS.smembers(PackagePings::PENDING)
    end
    assert_equal 'org/changed', repo.reload.full_name
    assert_equal [repo.id.to_s], REDIS.smembers(PackagePings::PENDING)
  end

  test 'logs outstanding IDs and limits each run to 3000' do
    REDIS.sadd(PackagePings::PENDING, (-3001..-1).to_a)
    Rails.logger.expects(:info).with('packages:flush_pings sending=1 pending=0')
    @task.execute
    assert_equal 1, REDIS.scard(PackagePings::SENDING)
    @task.execute
    assert_empty REDIS.smembers(PackagePings::SENDING)
  end

  test 'retries only the unacknowledged batch after a non-JSON response' do
    repos = create_list(:repository, 101, host: @host)
    repos.each(&:ping_packages_async)
    deliveries = []
    stub_request(:post, @url).to_return do |req|
      deliveries << JSON.parse(req.body)['repositories'].pluck('repository_id')
      { body: deliveries.size == 2 ? '<html>unavailable</html>' : '{"message":"pong"}' }
    end

    assert_raises(JSON::ParserError) { @task.execute }
    @task.execute
    assert_equal [100, 1, 1], deliveries.map(&:size)
    assert_equal deliveries.second, deliveries.last
    assert_equal repos.map(&:id).sort, deliveries.first(2).flatten.sort
  end

  test 'splits batches at 100 and discards deleted repositories' do
    repos = create_list(:repository, 101, host: @host)
    repos.each(&:ping_packages_async)
    delivered = []
    stub_request(:post, @url).to_return do |req|
      delivered << JSON.parse(req.body)['repositories'].pluck('repository_id')
      { body: '{"message":"pong"}' }
    end
    @task.execute
    assert_equal [100, 1], delivered.map(&:size)
    assert_equal repos.map(&:id).sort, delivered.flatten.sort

    repos.first.ping_packages_async
    repos.first.delete
    @task.execute
    assert_equal 2, delivered.size
    assert_empty REDIS.smembers(PackagePings::SENDING)
  end
end
