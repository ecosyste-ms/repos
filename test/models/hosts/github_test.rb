require "test_helper"

class Hosts::GithubTest < ActiveSupport::TestCase
  setup do
    @host = create(:github_host)
    @github = Hosts::Github.new(@host)
    @repository = create(:repository, host: @host, full_name: 'testuser/testrepo', owner: 'testuser')
  end

  test 'repository sync makes at most six requests on persistent GitHub timeouts' do
    @repository.update_column(:uuid, '140')
    Faraday::Retry::Middleware.any_instance.stubs(:sleep)
    request = stub_request(:get, "https://api.github.com/repositories/140").to_timeout

    assert_raises(Faraday::TimeoutError) { UpdateRepositoryWorker.new.perform(@repository.id) }
    assert_requested request, times: 6
  end

  context 'fetch_releases' do
    should 'fetch releases with manual pagination' do
      release = OpenStruct.new(
        id: 1,
        tag_name: 'v1.0.0',
        target_commitish: 'main',
        name: 'Release 1.0.0',
        body: 'First release',
        draft: false,
        prerelease: false,
        immutable: true,
        created_at: 1.day.ago,
        published_at: 1.day.ago,
        author: OpenStruct.new(login: 'testuser'),
        assets: []
      )

      last_response = mock('last_response')
      last_response.stubs(:rels).returns({})

      client = mock('client')
      client.expects(:releases).with('testuser/testrepo', per_page: 100).returns([release])
      client.stubs(:last_response).returns(last_response)

      @github.stubs(:api_client).with(nil, auto_paginate: false).returns(client)

      result, complete = @github.fetch_releases(@repository)

      assert_equal 1, result.length
      assert_equal 1, result.first[:uuid]
      assert_equal 'v1.0.0', result.first[:tag_name]
      assert result.first[:immutable]
      assert complete
    end

    should 'stop after max_pages' do
      release1 = OpenStruct.new(
        id: 1, tag_name: 'v1.0', target_commitish: 'main', name: 'r', body: 'b',
        draft: false, prerelease: false, immutable: false, created_at: Time.now, published_at: Time.now,
        author: OpenStruct.new(login: 'u'), assets: []
      )
      release2 = OpenStruct.new(
        id: 2, tag_name: 'v2.0', target_commitish: 'main', name: 'r2', body: 'b2',
        draft: false, prerelease: false, immutable: true, created_at: Time.now, published_at: Time.now,
        author: OpenStruct.new(login: 'u'), assets: []
      )

      page2_response = mock('page2_response')
      page2_response.stubs(:data).returns([release2])
      page2_response.stubs(:rels).returns({})

      next_rel = mock('next_rel')
      next_rel.stubs(:get).returns(page2_response)

      first_last_response = mock('first_last_response')
      first_last_response.stubs(:rels).returns({ next: next_rel })

      client = mock('client')
      client.expects(:releases).with('testuser/testrepo', per_page: 100).returns([release1])
      client.stubs(:last_response).returns(first_last_response)

      @github.stubs(:api_client).with(nil, auto_paginate: false).returns(client)

      result, complete = @github.fetch_releases(@repository, max_pages: 2)

      assert_equal 2, result.length
      assert_equal 'v1.0', result.first[:tag_name]
      assert_equal 'v2.0', result.last[:tag_name]
      assert complete
    end

    should 'report incomplete when max_pages leaves a next link' do
      release = OpenStruct.new(
        id: 1, tag_name: 'v1.0', target_commitish: 'main', name: 'r', body: 'b',
        draft: false, prerelease: false, immutable: false, created_at: Time.now, published_at: Time.now,
        author: OpenStruct.new(login: 'u'), assets: []
      )
      next_rel = mock('next_rel')
      last_response = mock('last_response')
      last_response.stubs(:rels).returns({ next: next_rel })
      client = mock('client')
      client.expects(:releases).with('testuser/testrepo', per_page: 100).returns([release])
      client.stubs(:last_response).returns(last_response)
      @github.stubs(:api_client).with(nil, auto_paginate: false).returns(client)

      result, complete = @github.fetch_releases(@repository, max_pages: 1)

      assert_equal 1, result.length
      assert_not complete
    end

    should 'return empty array on error' do
      client = mock('client')
      client.expects(:releases).raises(Octokit::NotFound)
      @github.stubs(:api_client).with(nil, auto_paginate: false).returns(client)

      result, complete = @github.fetch_releases(@repository)

      assert_equal [], result
      assert_not complete
    end
  end

  context 'download_releases' do
    should 'store immutability for new releases and refresh existing releases' do
      existing_release = create(
        :release,
        repository: @repository,
        uuid: '1',
        tag_name: 'v1.0.0',
        immutable: false,
        last_synced_at: 2.days.ago
      )
      unchanged_updated_at = 2.days.ago.change(usec: 0)
      unchanged_release = create(
        :release,
        repository: @repository,
        uuid: '2',
        tag_name: 'v2.0.0',
        immutable: false,
        updated_at: unchanged_updated_at
      )

      @github.stubs(:fetch_releases).with(@repository).returns([[
        { uuid: 1, tag_name: 'v1.0.0', immutable: true, last_synced_at: Time.current },
        { uuid: 2, tag_name: 'v2.0.0', immutable: false, last_synced_at: Time.current },
        { uuid: 3, tag_name: 'v3.0.0', immutable: false, last_synced_at: Time.current }
      ], true])

      @github.download_releases(@repository)

      assert_equal 3, @repository.releases.count
      assert existing_release.reload.immutable
      assert_not @repository.releases.find_by!(uuid: '3').immutable
      assert_operator existing_release.last_synced_at, :>, 2.days.ago
      assert_equal unchanged_updated_at, unchanged_release.reload.updated_at
    end

    should 'refresh asset download counts on existing releases without rewriting unchanged ones' do
      release = create(
        :release,
        repository: @repository,
        uuid: '1',
        tag_name: 'v1.0.0',
        immutable: false,
        assets: [{ 'name' => 'app.zip', 'download_count' => 1 }]
      )
      unchanged_updated_at = 2.days.ago.change(usec: 0)
      unchanged_release = create(
        :release,
        repository: @repository,
        uuid: '2',
        tag_name: 'v2.0.0',
        immutable: false,
        assets: [{ 'name' => 'app.zip', 'download_count' => 5, 'updated_at' => '2026-12-20T00:00:00.000Z' }],
        updated_at: unchanged_updated_at
      )

      @github.stubs(:fetch_releases).with(@repository).returns([[
        { uuid: 1, tag_name: 'v1.0.0', immutable: false, last_synced_at: Time.current,
          assets: [{ 'name' => 'app.zip', 'download_count' => 42 }] },
        { uuid: 2, tag_name: 'v2.0.0', immutable: false, last_synced_at: Time.current,
          assets: [{ 'name' => 'app.zip', 'download_count' => 5,
                     'updated_at' => Time.utc(2026, 12, 20) }.with_indifferent_access] }
      ], true])

      @github.download_releases(@repository)

      assert_equal 2, @repository.releases.count
      assert_equal 42, release.reload.assets.first['download_count']
      assert_equal unchanged_updated_at, unchanged_release.reload.updated_at
    end

    should 'batch changed assets by release and preserve empty lists and timestamps' do
      previous = 2.days.ago.change(usec: 0)
      releases = (1..51).map do |id|
        create(:release, :with_assets, repository: @repository, uuid: id.to_s, tag_name: "v#{id}",
               last_synced_at: previous, updated_at: previous)
        assets = id == 51 ? [] : [{ name: "app's #{id}.zip", download_count: id }]
        { uuid: id, tag_name: "v#{id}", immutable: false, assets: assets }
      end
      releases.first[:assets].first[:label] = "a\u0000b"
      unchanged = create(:release, :with_assets, repository: @repository, uuid: '52', tag_name: 'v52',
                         last_synced_at: previous, updated_at: previous)
      releases << { uuid: 52, tag_name: 'v52', immutable: false, assets: unchanged.assets }
      Hosts::Github.any_instance.stubs(:fetch_tags).returns([[], true])
      Hosts::Github.any_instance.stubs(:fetch_releases).returns([releases, true])
      updates = 0
      count_updates = ->(*args) { updates += 1 if args.last[:sql].match?(/UPDATE "?releases"? SET "?assets"?/i) }

      ActiveSupport::Notifications.subscribed(count_updates, 'sql.active_record') do
        DownloadTagsWorker.new.perform(@repository.id)
      end

      assert_equal 2, updates
      expected = releases.to_h { |r| [r[:uuid].to_s, r[:assets].map(&:stringify_keys)] }
      assert_equal expected, @repository.releases.pluck(:uuid, :assets).to_h
      assert_equal previous, unchanged.reload.last_synced_at
      assert_equal previous, unchanged.updated_at
      assert_equal 51, @repository.releases.where('updated_at > ? AND last_synced_at > ?', previous, previous).count
    end

    should 'delete releases GitHub no longer returns when the fetch is complete' do
      kept = create(:release, repository: @repository, uuid: '1', tag_name: 'v2', immutable: false)
      orphan = create(:release, repository: @repository, uuid: '99', tag_name: 'v2', immutable: nil)

      @github.stubs(:fetch_releases).with(@repository).returns([[
        { uuid: 1, tag_name: 'v2', immutable: false, last_synced_at: Time.current }
      ], true])

      @github.download_releases(@repository)

      assert Release.exists?(kept.id)
      assert_not Release.exists?(orphan.id)
      assert_equal 1, @repository.releases.count
    end

    should 'keep releases GitHub did not return when the fetch was truncated' do
      kept = create(:release, repository: @repository, uuid: '1', tag_name: 'v1')
      beyond_page_cap = create(:release, repository: @repository, uuid: '99', tag_name: 'v0.1')

      @github.stubs(:fetch_releases).with(@repository).returns([[
        { uuid: 1, tag_name: 'v1', immutable: false, last_synced_at: Time.current }
      ], false])

      @github.download_releases(@repository)

      assert Release.exists?(kept.id)
      assert Release.exists?(beyond_page_cap.id)
    end

    should 'touch only the tags whose linked release was deleted' do
      linked_tag = create(:tag, repository: @repository, name: 'v1', updated_at: 1.day.ago)
      kept_tag = create(:tag, repository: @repository, name: 'v2', updated_at: 1.day.ago)
      create(:release, repository: @repository, uuid: '1', tag_name: 'v1', tag: linked_tag)
      create(:release, repository: @repository, uuid: '2', tag_name: 'v2', tag: kept_tag)
      unchanged_updated_at = kept_tag.reload.updated_at

      @github.stubs(:fetch_releases).with(@repository).returns([[
        { uuid: 2, tag_name: 'v2', immutable: false, last_synced_at: Time.current }
      ], true])

      @github.download_releases(@repository)

      assert_operator linked_tag.reload.updated_at, :>, 1.hour.ago
      assert_equal unchanged_updated_at, kept_tag.reload.updated_at
    end

    should 'link new releases to existing tags on insert' do
      tag = create(:tag, repository: @repository, name: 'v1', updated_at: 1.day.ago)

      @github.stubs(:fetch_releases).with(@repository).returns([[
        { uuid: 1, tag_name: 'v1', immutable: false, last_synced_at: Time.current },
        { uuid: 2, tag_name: 'untagged', immutable: false, last_synced_at: Time.current }
      ], true])

      @github.download_releases(@repository)

      assert_equal tag.id, @repository.releases.find_by(uuid: '1').tag_id
      assert_nil @repository.releases.find_by(uuid: '2').tag_id
      assert_operator tag.reload.updated_at, :>, 1.hour.ago
    end

    should 'link existing unlinked releases and leave linked ones alone' do
      tag = create(:tag, repository: @repository, name: 'v1')
      linked_tag = create(:tag, repository: @repository, name: 'v2')
      unlinked = create(:release, repository: @repository, uuid: '1', tag_name: 'v1', immutable: false, updated_at: 1.day.ago)
      linked = create(:release, repository: @repository, uuid: '2', tag_name: 'v2', tag: linked_tag, immutable: false, updated_at: 1.day.ago)
      tagless = create(:release, repository: @repository, uuid: '3', tag_name: 'missing', immutable: false, updated_at: 1.day.ago)
      unchanged_updated_at = linked.reload.updated_at

      @github.stubs(:fetch_releases).with(@repository).returns([[
        { uuid: 1, tag_name: 'v1', immutable: false, last_synced_at: Time.current },
        { uuid: 2, tag_name: 'v2', immutable: false, last_synced_at: Time.current },
        { uuid: 3, tag_name: 'missing', immutable: false, last_synced_at: Time.current }
      ], true])

      @github.download_releases(@repository)

      assert_equal tag.id, unlinked.reload.tag_id
      assert_operator unlinked.updated_at, :>, 1.hour.ago
      assert_equal unchanged_updated_at, linked.reload.updated_at
      assert_nil tagless.reload.tag_id
    end
  end

  context 'fetch_tags' do
    should 'fetch tags via graphql' do
      graphql_response = {
        data: {
          repository: {
            refs: {
              pageInfo: { startCursor: 'abc', hasNextPage: false, endCursor: 'def' },
              nodes: [
                { name: 'v1.0.0', target: { __typename: 'Commit', oid: 'sha1', committer: { date: '2026-01-01' } } }
              ]
            }
          }
        }
      }

      @github.expects(:fetch_tags_graphql).with(@repository).returns(graphql_response)

      result, complete = @github.fetch_tags(@repository)

      assert_equal 1, result.length
      assert_equal 'v1.0.0', result.first[:name]
      assert_equal 'sha1', result.first[:sha]
      assert complete
    end

    should 'stop after max_pages' do
      page1_response = {
        data: {
          repository: {
            refs: {
              pageInfo: { startCursor: 'a', hasNextPage: true, endCursor: 'cursor1' },
              nodes: [
                { name: 'v1.0', target: { __typename: 'Commit', oid: 'sha1', committer: { date: '2026-01-01' } } }
              ]
            }
          }
        }
      }

      page2_response = {
        data: {
          repository: {
            refs: {
              pageInfo: { startCursor: 'b', hasNextPage: true, endCursor: 'cursor2' },
              nodes: [
                { name: 'v2.0', target: { __typename: 'Commit', oid: 'sha2', committer: { date: '2026-01-02' } } }
              ]
            }
          }
        }
      }

      @github.expects(:fetch_tags_graphql).with(@repository).returns(page1_response)
      @github.expects(:fetch_tags_graphql).with(@repository, 'cursor1').returns(page2_response)

      result, complete = @github.fetch_tags(@repository, max_pages: 2)

      assert_equal 2, result.length
      assert_equal 'v1.0', result.first[:name]
      assert_equal 'v2.0', result.last[:name]
      assert_not complete
    end

    should 'require every page to be error-free and fully mapped before cleanup' do
      node = { name: 'v1', target: { __typename: 'Commit', oid: 'sha1', committer: { date: '2026-01-01' } } }
      first = { data: { repository: { refs: { nodes: [node], pageInfo: { hasNextPage: true, endCursor: 'abc' } } } } }
      last = { nodes: [node.merge(name: 'v2')], pageInfo: { hasNextPage: false } }

      [
        [first.merge(errors: [{ message: 'partial result' }]), last],
        [first, last.merge(nodes: [nil])],
        [first, last.merge(nodes: [node.merge(target: nil)])],
        [first, last.merge(nodes: [node.merge(name: '')])],
        [first, last.merge(nodes: [node.merge(target: { __typename: 'Commit', oid: nil })])],
        [first, last.merge(nodes: [node.merge(target: { __typename: 'Tag', target: nil })])],
        [first, last.except(:pageInfo)],
        [first, last.except(:nodes)]
      ].each do |page, refs|
        @github.expects(:fetch_tags_graphql).with(@repository).returns(page)
        @github.expects(:fetch_tags_graphql).with(@repository, 'abc').returns({ data: { repository: { refs: refs } } })

        tags, complete = @github.fetch_tags(@repository)
        assert_equal 'v1', tags.first[:name]
        refute complete
      end
    end

    should 'return nil when graphql returns no data' do
      @github.expects(:fetch_tags_graphql).with(@repository).returns({ data: nil })

      result, complete = @github.fetch_tags(@repository)

      assert_nil result
      assert_not complete
    end
  end

  context 'download_tags' do
    should 'keep tree and blob refs without blocking cleanup of deleted tags' do
      create(:tag, repository: @repository, name: 'tree', sha: 'old')
      create(:tag, repository: @repository, name: 'gone', sha: 'abc')
      nodes = [
        { name: 'tree', target: { __typename: 'Tree' } },
        { name: 'blob', target: { __typename: 'Blob' } },
        { name: 'v1', target: { __typename: 'Tag', target: { oid: 'new' }, tagger: nil } }
      ]
      refs = { nodes: nodes, pageInfo: { hasNextPage: false } }
      stub_request(:post, 'https://api.github.com/graphql')
        .to_return(body: { data: { repository: { refs: refs } } }.to_json, headers: { 'Content-Type' => 'application/json' })
      Hosts::Github.any_instance.stubs(:fetch_releases).returns([[], false])

      DownloadTagsWorker.new.perform(@repository.id)

      assert_equal [['tree', 'old'], ['v1', 'new']], @repository.tags.order(:name).pluck(:name, :sha)
      assert_nil @repository.tags.find_by!(name: 'v1').published_at
    end

    should 'keep tag data after a failed page and reconcile it after a complete retry' do
      old = create(:tag, repository: @repository, name: 'old', sha: 'abc')
      manifest = create(:manifest, repository: nil, tag: old)
      dependency = create(:dependency, repository: @repository, manifest: manifest)
      release = create(:release, repository: @repository, tag: old, tag_name: 'old')
      node = { name: 'v2', target: { __typename: 'Commit', oid: 'sha2', committer: { date: '2026-01-01' } } }
      first = { data: { repository: { refs: { nodes: [node], pageInfo: { hasNextPage: true, endCursor: 'abc' } } } } }
      failed = { data: nil, errors: [{ message: 'temporary failure' }] }
      last = { data: { repository: { refs: { nodes: [node.merge(name: 'v1')], pageInfo: { hasNextPage: false } } } } }
      responses = [first, failed, first, last].map do |page|
        { body: page.to_json, headers: { 'Content-Type' => 'application/json' } }
      end
      stub_request(:post, 'https://api.github.com/graphql').to_return(*responses)
      Hosts::Github.any_instance.stubs(:fetch_releases).returns([[], false])

      DownloadTagsWorker.new.perform(@repository.id)

      assert_equal %w[old v2], @repository.tags.order(:name).pluck(:name)
      assert_equal old.id, release.reload.tag_id
      assert Manifest.exists?(manifest.id)
      assert Dependency.exists?(dependency.id)

      DownloadTagsWorker.new.perform(@repository.id)

      assert_equal %w[v1 v2], @repository.tags.order(:name).pluck(:name)
      assert_nil release.reload.tag_id
      refute Manifest.exists?(manifest.id)
      refute Dependency.exists?(dependency.id)
    end

    should 'update moved tags, delete orphans and insert new tags when the fetch is complete' do
      moved = create(:tag, repository: @repository, name: 'v2', sha: 'oldsha', dependencies_parsed_at: 1.day.ago, dependency_job_id: 'job')
      kept_manifest = create(:manifest, repository: nil, tag: moved)
      orphan = create(:tag, repository: @repository, name: 'gone', sha: 'deadsha')
      orphan_manifest = create(:manifest, repository: nil, tag: orphan)
      orphan_dependency = create(:dependency, repository: @repository, manifest: orphan_manifest)
      @repository.update_columns(tags_count: 2)

      @github.stubs(:fetch_tags).with(@repository).returns([[
        { name: 'v2', sha: 'newsha', kind: 'commit', published_at: Time.current },
        { name: 'v2.1', sha: 'abc', kind: 'commit', published_at: Time.current }
      ], true])

      @github.download_tags(@repository)

      moved.reload
      assert_equal 'newsha', moved.sha
      assert_nil moved.dependencies_parsed_at
      assert_nil moved.dependency_job_id
      assert Manifest.exists?(kept_manifest.id)
      assert_not Tag.exists?(orphan.id)
      assert_not Manifest.exists?(orphan_manifest.id)
      assert_not Dependency.exists?(orphan_dependency.id)
      assert @repository.tags.exists?(name: 'v2.1')
      assert_equal 2, @repository.reload.tags_count
    end

    should 'keep tags GitHub did not return when the fetch was truncated' do
      beyond_page_cap = create(:tag, repository: @repository, name: 'v0.0.1', sha: 'oldsha')

      @github.stubs(:fetch_tags).with(@repository).returns([[
        { name: 'v2', sha: 'abc', kind: 'commit', published_at: Time.current }
      ], false])

      @github.download_tags(@repository)

      assert Tag.exists?(beyond_page_cap.id)
      assert_equal 2, @repository.reload.tags_count
    end

    should 'touch only the releases linked to moved tags' do
      moved = create(:tag, repository: @repository, name: 'v2', sha: 'oldsha')
      unmoved = create(:tag, repository: @repository, name: 'v1', sha: 'samesha')
      moved_release = create(:release, repository: @repository, tag_name: 'v2', tag: moved, updated_at: 1.day.ago)
      unmoved_release = create(:release, repository: @repository, tag_name: 'v1', tag: unmoved, updated_at: 1.day.ago)
      unchanged_updated_at = unmoved_release.reload.updated_at

      @github.stubs(:fetch_tags).with(@repository).returns([[
        { name: 'v2', sha: 'newsha', kind: 'commit', published_at: Time.current },
        { name: 'v1', sha: 'samesha', kind: 'commit', published_at: Time.current }
      ], true])

      @github.download_tags(@repository)

      assert_operator moved_release.reload.updated_at, :>, 1.hour.ago
      assert_equal unchanged_updated_at, unmoved_release.reload.updated_at
    end

    should 'link waiting releases when their tag arrives' do
      release = create(:release, repository: @repository, tag_name: 'v1', updated_at: 1.day.ago)

      @github.stubs(:fetch_tags).with(@repository).returns([[
        { name: 'v1', sha: 'abc', kind: 'commit', published_at: Time.current }
      ], true])

      @github.download_tags(@repository)

      assert_equal @repository.tags.find_by(name: 'v1').id, release.reload.tag_id
      assert_operator release.updated_at, :>, 1.hour.ago
    end

    should 'not write linked releases when nothing changed' do
      tag = create(:tag, repository: @repository, name: 'v1', sha: 'abc')
      release = create(:release, repository: @repository, tag_name: 'v1', tag: tag, updated_at: 1.day.ago)
      unchanged_updated_at = release.reload.updated_at

      @github.stubs(:fetch_tags).with(@repository).returns([[
        { name: 'v1', sha: 'abc', kind: 'commit', published_at: Time.current }
      ], true])

      @github.download_tags(@repository)

      assert_equal unchanged_updated_at, release.reload.updated_at
    end

    should 'clear links to orphaned tags' do
      orphan = create(:tag, repository: @repository, name: 'gone', sha: 'deadsha')
      release = create(:release, repository: @repository, tag_name: 'gone', tag: orphan, updated_at: 1.day.ago)

      @github.stubs(:fetch_tags).with(@repository).returns([[
        { name: 'v1', sha: 'abc', kind: 'commit', published_at: Time.current }
      ], true])

      @github.download_tags(@repository)

      assert_nil release.reload.tag_id
      assert_operator release.updated_at, :>, 1.hour.ago
    end

    should 'link releases end to end through Repository#download_tags' do
      Hosts::Github.any_instance.stubs(:fetch_tags).returns([[
        { name: 'v1', sha: 'abc', kind: 'commit', published_at: Time.current }
      ], true])
      Hosts::Github.any_instance.stubs(:fetch_releases).returns([[
        { uuid: 1, tag_name: 'v1', immutable: false, last_synced_at: Time.current }
      ], true])

      @repository.download_tags

      assert_equal @repository.tags.find_by(name: 'v1').id, @repository.releases.find_by(uuid: '1').tag_id
    end

    should 'avoid the release request when GitHub and Repos both have no releases' do
      data = { repository: { refs: { nodes: [], pageInfo: { hasNextPage: false } }, releases: { totalCount: 0 } } }
      query = stub_request(:post, 'https://api.github.com/graphql')
        .to_return(body: { data: data }.to_json, headers: { 'Content-Type' => 'application/json' })

      DownloadTagsWorker.new.perform(@repository.id)

      assert_requested query, times: 1
      assert_requested(:post, 'https://api.github.com/graphql') { |r| JSON.parse(r.body)['query'].include?('totalCount') }
      assert_not_requested :get, %r{\Ahttps://api\.github\.com/repos/.*/releases}
    end

    should 'import all pages of tags without requesting an empty release list' do
      node = { name: 'v1', target: { __typename: 'Commit', oid: 'abc' } }
      first = { refs: { nodes: [node], pageInfo: { hasNextPage: true, endCursor: 'next' } }, releases: { totalCount: 0 } }
      last = { refs: { nodes: [node.merge(name: 'v2')], pageInfo: { hasNextPage: false } } }
      stub_request(:post, 'https://api.github.com/graphql').to_return(*[first, last].map do |page|
        { body: { data: { repository: page } }.to_json, headers: { 'Content-Type' => 'application/json' } }
      end)

      DownloadTagsWorker.new.perform(@repository.id)

      assert_equal %w[v1 v2], @repository.tags.order(:name).pluck(:name)
      assert @repository.reload.tags_last_synced_at
      assert_not_requested :get, %r{\Ahttps://api\.github\.com/repos/.*/releases}
    end

    should 'request releases if a later tag page has errors despite an initial zero count' do
      node = { name: 'v1', target: { __typename: 'Commit', oid: 'abc' } }
      first = { refs: { nodes: [node], pageInfo: { hasNextPage: true, endCursor: 'next' } }, releases: { totalCount: 0 } }
      last = { refs: { nodes: [], pageInfo: { hasNextPage: false } } }
      Hosts::Github.any_instance.stubs(:fetch_tags_graphql)
        .returns(data: { repository: first }).then.returns(data: { repository: last }, errors: [{ message: 'partial' }])
      Hosts::Github.any_instance.expects(:fetch_releases).returns([[], true])

      DownloadTagsWorker.new.perform(@repository.id)

      assert_equal ['v1'], @repository.tags.pluck(:name)
      assert_nil @repository.reload.tags_last_synced_at
    end

    should 'import annotated and lightweight tags with their original timestamps' do
      Hosts::Github.any_instance.stubs(:fetch_random_token).returns('test-token')
      Hosts::Github.any_instance.stubs(:fetch_releases).returns([[], false])
      nodes = [
        { name: 'v1', target: { __typename: 'Tag', target: { oid: 'abc' }, tagger: { date: '2026-01-01T02:00:00+02:00' } } },
        { name: 'v2', target: { __typename: 'Commit', oid: 'def', committer: { date: '2026-01-02T12:00:00Z' } } }
      ]
      refs = { nodes: nodes, pageInfo: { hasNextPage: false } }
      stub_request(:post, 'https://api.github.com/graphql')
        .with(headers: { 'Authorization' => 'token test-token' })
        .to_return(body: { data: { repository: { refs: refs } } }.to_json, headers: { 'Content-Type' => 'application/json' })

      DownloadTagsWorker.new.perform(@repository.id)

      assert_equal [
        ['v1', 'tag', 'abc', Time.utc(2026, 1, 1)],
        ['v2', 'commit', 'def', Time.utc(2026, 1, 2, 12)]
      ], @repository.tags.order(:name).pluck(:name, :kind, :sha, :published_at)
    end

    should 'fetch releases when the GraphQL response has errors despite a zero count' do
      data = { repository: { refs: { nodes: [], pageInfo: { hasNextPage: false } }, releases: { totalCount: 0 } } }
      Hosts::Github.any_instance.stubs(:fetch_tags_graphql).returns(data: data, errors: [{ message: 'partial' }])
      Hosts::Github.any_instance.expects(:fetch_releases).returns([[], false])

      DownloadTagsWorker.new.perform(@repository.id)
    end

    should 'check for releases even without tags when the count is positive' do
      data = { repository: { refs: { nodes: [], pageInfo: { hasNextPage: false } }, releases: { totalCount: 1 } } }
      Hosts::Github.any_instance.stubs(:fetch_tags_graphql).returns(data: data)
      Hosts::Github.any_instance.expects(:fetch_releases).returns([[
        { uuid: 1, tag_name: 'v1', immutable: false, last_synced_at: Time.current }
      ], true])

      DownloadTagsWorker.new.perform(@repository.id)
      assert @repository.releases.exists?(uuid: '1')
    end

    should 'reconcile stored releases even when GraphQL reports zero' do
      create(:release, repository: @repository, uuid: '1', tag_name: 'v1')
      data = { repository: { refs: { nodes: [], pageInfo: { hasNextPage: false } }, releases: { totalCount: 0 } } }
      Hosts::Github.any_instance.stubs(:fetch_tags_graphql).returns(data: data)
      Hosts::Github.any_instance.expects(:fetch_releases).returns([[], true])

      DownloadTagsWorker.new.perform(@repository.id)
      assert_empty @repository.releases.reload
    end

    should 'sync releases without advancing freshness when the tag fetch fails' do
      @repository.update_columns(tags_count: nil, tags_last_synced_at: nil)
      Hosts::Github.any_instance.stubs(:fetch_tags).returns([nil, false])
      Hosts::Github.any_instance.stubs(:fetch_releases).returns([[
        { uuid: 1, tag_name: 'v1', immutable: false, last_synced_at: Time.current }
      ], true])

      DownloadTagsWorker.new.perform(@repository.id)

      @repository.reload
      assert @repository.releases.exists?(uuid: '1')
      assert_nil @repository.tags_last_synced_at
    end

    should 'leave tags due when the tag fetch raises an ignored error' do
      @repository.update_columns(tags_last_synced_at: nil)
      Hosts::Github.any_instance.stubs(:fetch_tags).raises(Octokit::NotFound)
      Hosts::Github.any_instance.stubs(:fetch_releases).returns([[], false])

      DownloadTagsWorker.new.perform(@repository.id)

      assert_nil @repository.reload.tags_last_synced_at
    end

    should 'remove stored releases when GitHub returns a complete empty list' do
      release = create(:release, repository: @repository, uuid: '1', tag_name: 'v1')
      Hosts::Github.any_instance.stubs(:fetch_tags).returns([nil, false])
      Hosts::Github.any_instance.stubs(:fetch_releases).returns([[], true])

      DownloadTagsWorker.new.perform(@repository.id)

      assert_not Release.exists?(release.id)
    end

    should 'keep stored releases when the release fetch fails' do
      release = create(:release, repository: @repository, uuid: '1', tag_name: 'v1')
      Hosts::Github.any_instance.stubs(:fetch_tags).returns([nil, false])
      Hosts::Github.any_instance.stubs(:fetch_releases).returns([[], false])

      DownloadTagsWorker.new.perform(@repository.id)

      assert Release.exists?(release.id)
    end
  end

  context 'recently_changed_repo_names' do
    setup do
      @now = Time.now.utc
      @first = {
        "newest" => { "created_at" => @now.iso8601 },
        "oldest" => { "id" => 100, "created_at" => @now.iso8601 },
        "names" => ["x/y"]
      }
    end

    should 'return empty when first page is blank' do
      @github.stubs(:load_repo_names).with.returns({})

      assert_equal [], @github.recently_changed_repo_names
    end

    should 'return first page names when second page is blank' do
      @github.stubs(:load_repo_names).with.returns(@first)
      @github.stubs(:load_repo_names).with(100).returns({})

      assert_equal ["x/y"], @github.recently_changed_repo_names
    end

    should 'return names collected so far when a later page is blank' do
      page2 = {
        "names" => ["a/b", "c/d"],
        "oldest" => { "id" => 90, "created_at" => (@now - 10.minutes).iso8601 }
      }
      @github.stubs(:load_repo_names).with.returns(@first)
      @github.stubs(:load_repo_names).with(100).returns(page2)
      @github.stubs(:load_repo_names).with(90).returns({})

      assert_equal ["x/y", "a/b", "c/d"], @github.recently_changed_repo_names(1.hour)
    end

    should 'paginate until oldest is past the target time' do
      page2 = {
        "names" => ["a/b"],
        "oldest" => { "id" => 90, "created_at" => (@now - 10.minutes).iso8601 }
      }
      page3 = {
        "names" => ["c/d", "a/b"],
        "oldest" => { "id" => 80, "created_at" => (@now - 2.hours).iso8601 }
      }
      @github.stubs(:load_repo_names).with.returns(@first)
      @github.stubs(:load_repo_names).with(100).returns(page2)
      @github.stubs(:load_repo_names).with(90).returns(page3)

      assert_equal ["x/y", "a/b", "c/d"], @github.recently_changed_repo_names(1.hour)
    end
  end

  context 'load_owner_repos_names' do
    setup do
      @owner = OpenStruct.new(login: 'testuser')
    end

    should 'fetch repo names with manual pagination' do
      repo = { full_name: 'testuser/repo1' }

      last_response = mock('last_response')
      last_response.stubs(:rels).returns({})

      client = mock('client')
      client.expects(:repos).with('testuser', type: 'all', per_page: 100).returns([repo])
      client.stubs(:last_response).returns(last_response)

      @github.stubs(:api_client).with(nil, auto_paginate: false).returns(client)

      result = @github.load_owner_repos_names(@owner)

      assert_equal ['testuser/repo1'], result
    end

    should 'stop after max_pages' do
      repo1 = { full_name: 'testuser/repo1' }
      repo2 = { full_name: 'testuser/repo2' }

      page2_response = mock('page2_response')
      page2_response.stubs(:data).returns([repo2])
      page2_response.stubs(:rels).returns({})

      next_rel = mock('next_rel')
      next_rel.stubs(:get).returns(page2_response)

      first_last_response = mock('first_last_response')
      first_last_response.stubs(:rels).returns({ next: next_rel })

      client = mock('client')
      client.expects(:repos).with('testuser', type: 'all', per_page: 100).returns([repo1])
      client.stubs(:last_response).returns(first_last_response)

      @github.stubs(:api_client).with(nil, auto_paginate: false).returns(client)

      result = @github.load_owner_repos_names(@owner, max_pages: 2)

      assert_equal ['testuser/repo1', 'testuser/repo2'], result
    end

    should 'return empty array on error' do
      client = mock('client')
      client.expects(:repos).raises(Octokit::NotFound)
      @github.stubs(:api_client).with(nil, auto_paginate: false).returns(client)

      result = @github.load_owner_repos_names(@owner)

      assert_equal [], result
    end
  end
end
