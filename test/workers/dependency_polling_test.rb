require 'test_helper'

class DependencyPollingTest < ActiveSupport::TestCase
  setup do
    SidekiqUniqueJobs.config.stubs(:lock_prefix).returns("polling:#{SecureRandom.uuid}")
    ParseDependenciesWorker.clear
    ParseTagDependenciesWorker.clear
    Sidekiq::Testing.server_middleware { |chain| chain.add SidekiqUniqueJobs::Middleware::Server }
  end

  teardown do
    Sidekiq::Testing.server_middleware { |chain| chain.remove SidekiqUniqueJobs::Middleware::Server }
  end

  test 'repository polls until Parser returns dependencies' do
    check_polling(create(:github_repository), ParseDependenciesWorker)
  end

  test 'tag polls until Parser returns dependencies' do
    check_polling(create(:tag, repository: create(:github_repository)), ParseTagDependenciesWorker)
  end

  test 'a failed poll keeps its lock for retry and a terminal error releases it' do
    record = create(:github_repository, dependency_job_id: SecureRandom.uuid)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/#{record.dependency_job_id}")
      .to_timeout.then.to_return(body: { status: 'error' }.to_json)

    record.parse_dependencies_async
    job = ParseDependenciesWorker.jobs.sole.deep_dup
    assert_raises(Faraday::TimeoutError) { ParseDependenciesWorker.perform_one }
    assert_not record.reload.parse_dependencies_async
    ParseDependenciesWorker.process_job(job)
    assert_nil record.reload.dependency_job_id
    assert_empty ParseDependenciesWorker.jobs
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url })
      .to_return(body: { id: SecureRandom.uuid, status: 'error' }.to_json)
    assert record.parse_dependencies_async
    ParseDependenciesWorker.perform_one
  end

  test 'a direct repository parse schedules its own follow-up' do
    record = create(:github_repository)
    id = SecureRandom.uuid
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url })
      .to_return(body: { id: id, status: 'queued' }.to_json)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/#{id}").to_return(body: { status: 'error' }.to_json)

    record.parse_dependencies
    assert_equal id, record.reload.dependency_job_id
    assert_in_delta 10.minutes.from_now.to_f, ParseDependenciesWorker.jobs.sole.fetch('at'), 2
    ParseDependenciesWorker.perform_one
    assert_nil record.reload.dependency_job_id
  end

  test 'a transient Redis failure retries the repository poll without repeating the parse' do
    record = create(:github_repository, dependency_job_id: SecureRandom.uuid)
    poll = stub_pending_poll(record)
    ParseDependenciesWorker.expects(:perform_in).with(10.minutes, record.id).twice
      .raises(RedisClient::ConnectionError).then.returns('scheduled')
    Rails.error.expects(:report).never

    record.parse_dependencies_async
    ParseDependenciesWorker.perform_one
    assert_requested poll, times: 1
  end

  test 'a persistent enqueue failure reports the tag and keeps its Parser reference' do
    tag = create(:tag, repository: create(:github_repository), dependency_job_id: SecureRandom.uuid)
    id = tag.dependency_job_id
    stub_pending_poll(tag)
    error = RedisClient::ReadTimeoutError.new('timed out')
    ParseTagDependenciesWorker.expects(:perform_in).with(10.minutes, tag.id).times(3).raises(error)
    Rails.error.expects(:report).with(error, handled: true,
      context: { worker: 'ParseTagDependenciesWorker', record_id: tag.id })

    tag.parse_dependencies_async
    ParseTagDependenciesWorker.perform_one
    assert_equal id, tag.reload.dependency_job_id
  end

  test 'a duplicate after a Redis failure reports the uncertain enqueue' do
    record = create(:github_repository, dependency_job_id: SecureRandom.uuid)
    stub_pending_poll(record)
    error = RedisClient::ConnectionError.new('connection lost')
    ParseDependenciesWorker.expects(:perform_in).twice.raises(error).then.returns(nil)
    Rails.error.expects(:report).with(error, handled: true,
      context: { worker: 'ParseDependenciesWorker', record_id: record.id })

    record.parse_dependencies_async
    ParseDependenciesWorker.perform_one
  end

  test 'a fresh parse replaces an old job and polls the replacement under the same lock' do
    record = create(:github_repository, dependency_job_id: 'old', fork: true)
    manifest = create(:manifest, repository: record, ecosystem: 'npm', filepath: 'yarn.lock', kind: 'lockfile', sha: nil)
    create(:dependency, repository: record, manifest: manifest, package_name: 'base62')
    submit = stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url })
      .to_return(body: { status: 'queued', id: 'replacement' }.to_json)
    file = { path: 'yarn.lock', ecosystem: 'npm', kind: 'lockfile', dependencies: [{ name: 'other' }] }
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/replacement")
      .to_return(body: { status: 'complete', results: { manifests: [file] } }.to_json)

    assert ParseDependenciesWorker.perform_async(record.id, true)
    assert_not record.parse_dependencies_async
    ParseDependenciesWorker.perform_one
    assert_equal 'replacement', record.reload.dependency_job_id
    assert_equal [record.id], ParseDependenciesWorker.jobs.sole['args']
    assert_not ParseDependenciesWorker.perform_async(record.id, true)
    ParseDependenciesWorker.perform_one
    assert_requested submit, times: 1
    assert_equal ['other'], manifest.dependencies.reload.pluck(:package_name)
    assert_nil record.reload.dependency_job_id
  end

  test 'a transient submission or poll failure retries without recording a successful parse' do
    record = create(:github_repository, dependencies_parsed_at: 1.month.ago)
    before = record.reload.dependencies_parsed_at
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url })
      .to_return(status: 429).then.to_return(body: { id: 'submitted', status: 'queued' }.to_json)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/submitted")
      .to_return(status: 503).then.to_return(body: { status: 'error' }.to_json)

    record.parse_dependencies_async
    2.times do
      job = ParseDependenciesWorker.jobs.sole.deep_dup
      assert_raises(Faraday::ServerError) { ParseDependenciesWorker.perform_one }
      ParseDependenciesWorker.process_job(job)
    end
    assert_nil record.reload.dependency_job_id
    assert_equal before, record.dependencies_parsed_at
    assert_empty ParseDependenciesWorker.jobs
  end

  test 'a late response cannot replace a newer job' do
    record = create(:github_repository, dependency_job_id: 'old')
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/old").to_return do
      record.update_column(:dependency_job_id, 'new')
      { body: { status: 'complete', results: { manifests: [] } }.to_json }
    end
    record.parse_dependencies_async
    ParseDependenciesWorker.perform_one
    assert_equal 'new', record.reload.dependency_job_id
    assert_nil record.dependencies_parsed_at
  end

  test 'failed files keep previous dependencies while valid files update' do
    record = create(:github_repository, dependency_job_id: 'partial', dependencies_parsed_at: 1.month.ago)
    before = record.reload.dependencies_parsed_at
    manifest = create(:manifest, repository: record, ecosystem: 'npm', filepath: 'package.json')
    create(:dependency, repository: record, manifest: manifest, package_name: 'keep')
    files = [
      { path: 'package.json', ecosystem: 'npm', kind: 'manifest', success: false, dependencies: [] },
      { path: 'yarn.lock', ecosystem: 'npm', kind: 'lockfile', success: true, dependencies: [{ name: 'added' }] }
    ]
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/partial")
      .to_return(body: { status: 'complete', results: { manifests: files } }.to_json)

    record.parse_dependencies_async
    ParseDependenciesWorker.perform_one
    assert_nil record.reload.dependency_job_id
    assert_equal before, record.dependencies_parsed_at
    assert_equal %w[added keep], Dependency.where(repository_id: record.id).pluck(:package_name).sort
  end

  def stub_pending_poll(record)
    id = record.dependency_job_id
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/#{id}")
      .to_return(body: { id: id, status: 'working' }.to_json)
  end

  def check_polling(record, worker)
    dependency = { name: 'example.org/dep', requirement: 'v1.0.0', type: 'runtime' }
    manifest = { path: 'go.sum', ecosystem: 'go', kind: 'lockfile', dependencies: [dependency] }
    job = { id: SecureRandom.uuid }
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url })
      .to_return(body: job.merge(status: 'queued').to_json)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/#{job[:id]}").to_return(
      { body: job.merge(status: 'working').to_json },
      lambda do |_request|
        record.parse_dependencies_async
        { body: job.merge(status: 'complete', results: { manifests: [manifest] }).to_json }
      end
    )

    record.parse_dependencies_async
    2.times do
      worker.perform_one
      assert_equal job[:id], record.reload.dependency_job_id
      assert_in_delta 10.minutes.from_now.to_f, worker.jobs.sole.fetch('at'), 2
      record.parse_dependencies_async
      assert_equal 1, worker.jobs.size
    end

    worker.perform_one
    assert_nil record.reload.dependency_job_id
    assert_equal 'example.org/dep', record.manifests.sole.dependencies.sole.package_name
    assert_empty worker.jobs
  end
end
