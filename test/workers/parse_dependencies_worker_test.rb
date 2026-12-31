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

    should 'skip manifest and dependency queries for a superseded poll' do
      host = create(:host)
      repository = create(:repository, host: host)
      manifest = create(:manifest, repository: repository)
      create(:dependency, repository: repository, manifest: manifest)

      queries = []
      callback = lambda { |_name, _start, _finish, _id, payload|
        queries << payload[:sql] if payload[:sql].present?
      }

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        ParseDependenciesWorker.new.perform(repository.id, false, 'superseded')
      end

      manifest_queries = queries.select { |q| q.include?('manifests') }
      dependency_queries = queries.select { |q| q.include?('dependencies') }
      assert_empty manifest_queries
      assert_empty dependency_queries
    end

    should 'compare multiple files together and keep unchanged dependency rows' do
      repo = create(:github_repository)
      files = Array.new(12) do |i|
        { path: "packages/#{i}/package.json", ecosystem: 'npm', kind: 'manifest',
          dependencies: [{ name: "dep-#{i}", requirement: '1', type: 'runtime' }] }
      end
      parse = lambda do
        stub_request(:post, %r{/api/v1/jobs}).to_return(body: {status: 'complete', results: {manifests: files}}.to_json)
        ParseDependenciesWorker.new.perform(repo.id)
      end
      parse.call
      scope = Dependency.where(repository_id: repo.id)
      previous = scope.pluck(:package_name, :id).to_h
      files.first[:dependencies].clear
      files.last[:dependencies].first[:requirement] = '2'
      queries = []
      capture = ->(*args) { queries << args.last[:sql] }
      ActiveSupport::Notifications.subscribed(capture, 'sql.active_record') { parse.call }
      assert_equal 2, queries.grep(/SELECT .* FROM "dependencies"/).size
      assert_operator queries.grep(/SELECT .* FROM "manifests"/).size, :<=, 3
      assert_equal previous.except('dep-0', 'dep-11'), scope.where.not(package_name: 'dep-11').pluck(:package_name, :id).to_h
      assert_equal '2', scope.find_by!(package_name: 'dep-11').requirements
    end

    should 'reuse matching SHAs and replace the old manifest when the SHA changes' do
      repo = create(:github_repository)
      file = { path: 'package.json', ecosystem: 'npm', kind: 'manifest', sha: 123,
               dependencies: [{ name: 'left-pad', requirement: '1' }] }
      parse = lambda do
        stub_request(:post, %r{/api/v1/jobs}).to_return(body: {status: 'complete', results: {manifests: [file]}}.to_json)
        ParseDependenciesWorker.new.perform(repo.id)
        repo.reload
      end
      parse.call
      old = repo.manifests.sole
      old_dependency = old.dependencies.sole
      stamp = repo.usage_updated_at
      queries = []
      capture = ->(*args) { queries << args.last[:sql] }
      travel 1.minute do
        ActiveSupport::Notifications.subscribed(capture, 'sql.active_record') { parse.call }
        assert_empty queries.grep(/SELECT .* FROM "dependencies"/)
        assert_equal old_dependency.id, repo.manifests.sole.dependencies.sole.id
        assert_equal stamp, repo.usage_updated_at
      end
      travel 2.minutes do
        file[:sha] = 'new-sha'
        file[:dependencies].first[:requirement] = '2'
        parse.call
        assert_equal 'new-sha', repo.manifests.sole.sha
        assert_equal '2', repo.manifests.sole.dependencies.sole.requirements
        refute Manifest.exists?(old.id)
        refute Dependency.exists?(old_dependency.id)
        assert_operator repo.usage_updated_at, :>, stamp
      end
    end

    should 'compare repeated files across batches against the preceding write' do
      repo = create(:github_repository)
      files = Array.new(10) do |i|
        {path: "#{i}/package.json", ecosystem: 'npm', kind: 'manifest', dependencies: [{name: "dep-#{i}"}]}
      end
      files << files.first.merge(dependencies: [{name: 'replacement'}])
      stub_request(:post, %r{/api/v1/jobs}).to_return(body: {status: 'complete', results: {manifests: files}}.to_json)
      ParseDependenciesWorker.new.perform(repo.id)
      assert_equal 10, repo.manifests.count
      assert_equal ['replacement'], repo.manifests.find_by!(filepath: '0/package.json').dependencies.pluck(:package_name)
      assert_equal 10, Dependency.where(repository_id: repo.id).count
    end

    should 'compare repeated entries for a file against the last write' do
      repo = create(:github_repository)
      file = { path: 'package.json', ecosystem: 'npm', kind: 'manifest', dependencies: [] }
      files = [file.merge(dependencies: [{name: 'base62'}]), file]
      stub_request(:post, %r{/api/v1/jobs}).to_return(body: {status: 'complete', results: {manifests: files}}.to_json)
      ParseDependenciesWorker.new.perform(repo.id)
      assert_equal 1, repo.manifests.count
      assert_empty Dependency.where(repository_id: repo.id)
    end
  end
end
