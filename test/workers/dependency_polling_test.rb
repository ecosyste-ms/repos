require 'test_helper'

class DependencyPollingTest < ActiveSupport::TestCase
  setup do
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

  def check_polling(record, worker)
    worker.clear
    dependency = { name: 'example.org/dep', requirement: 'v1.0.0', type: 'runtime' }
    manifest = { path: 'go.sum', ecosystem: 'go', kind: 'lockfile', dependencies: [dependency] }
    job = { id: SecureRandom.uuid }
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: record.download_url })
      .to_return(body: job.merge(status: 'queued').to_json)
    stub_request(:get, "#{PARSER_DOMAIN}/api/v1/jobs/#{job[:id]}").to_return(
      { body: job.merge(status: 'working').to_json },
      { body: job.merge(status: 'complete', results: { manifests: [manifest] }).to_json }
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
