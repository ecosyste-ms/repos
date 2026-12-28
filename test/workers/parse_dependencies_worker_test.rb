require 'test_helper'

class ParseDependenciesWorkerTest < ActiveSupport::TestCase
  context '#perform' do
    should 'call parse_dependencies on repository' do
      host = create(:host)
      repository = create(:repository, host: host)

      Repository.any_instance.expects(:parse_dependencies).once

      worker = ParseDependenciesWorker.new
      worker.perform(repository.id)
    end

    should 'keep dependency rows when a lockfile is reordered and remove dropped dependencies' do
      repository = create(:github_repository)
      first = { name: 'left-pad', requirement: '1.3.0', type: 'runtime' }
      second = { name: 'base62', requirement: '0.1.1', type: 'runtime' }
      worker = ParseDependenciesWorker.new

      parse = lambda do |dependencies|
        file = { path: 'package-lock.json', ecosystem: 'npm', kind: 'lockfile', dependencies: dependencies }
        response = { status: 'complete', results: { manifests: [file] } }
        stub_request(:post, %r{/api/v1/jobs}).to_return(body: response.to_json)
        worker.perform(repository.id)
      end

      parse.call([first, second])
      rows = Dependency.where(repository_id: repository.id)
      ids = rows.pluck(:package_name, :id).to_h
      assert_equal %w[base62 left-pad], ids.keys.sort

      parse.call([second, first, first])
      assert_equal ids, rows.pluck(:package_name, :id).to_h

      parse.call([first])
      assert_equal [['left-pad', '1.3.0', false]], rows.pluck(:package_name, :requirements, :direct)
    end

    should 'handle non-existent repository gracefully' do
      worker = ParseDependenciesWorker.new

      assert_nothing_raised do
        worker.perform(999999)
      end
    end

    should 'eager load manifests but not dependencies' do
      host = create(:host)
      repository = create(:repository, host: host)
      manifest = create(:manifest, repository: repository)
      create(:dependency, repository: repository, manifest: manifest)

      Repository.any_instance.stubs(:parse_dependencies)

      queries = []
      callback = lambda { |_name, _start, _finish, _id, payload|
        queries << payload[:sql] if payload[:sql].present?
      }

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        ParseDependenciesWorker.new.perform(repository.id)
      end

      manifest_queries = queries.select { |q| q.include?('manifests') }
      dependency_queries = queries.select { |q| q.include?('dependencies') }
      assert manifest_queries.any?, "Should eager load manifests"
      assert_empty dependency_queries, "Should not eager load dependencies"
    end
  end
end
