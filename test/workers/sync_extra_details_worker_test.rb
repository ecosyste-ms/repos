require 'test_helper'

class SyncExtraDetailsWorkerTest < ActiveSupport::TestCase
  setup do
    @repo = create(:github_repository, files_changed: true, pushed_at: 1.hour.ago, tags_last_synced_at: 2.days.ago)
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil)
    Hosts::Github.any_instance.stubs(:get_file_list).returns(['README.md'])
    stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: @repo.download_url })
      .to_return(body: { status: 'complete', results: { manifests: [] } }.to_json)
    page = { refs: { nodes: [], pageInfo: { hasNextPage: false } }, releases: { totalCount: 0 } }
    @tags = stub_request(:post, 'https://api.github.com/graphql')
      .to_return(headers: { 'Content-Type' => 'application/json' }, body: { data: { repository: page } }.to_json)
  end

  test 'a recent tag check leaves dependency and metadata imports intact' do
    @repo.update_column(:tags_last_synced_at, 1.month.ago + 1.minute)
    SyncExtraDetailsWorker.new.perform(@repo.id)

    assert_not_requested @tags
    assert @repo.reload.dependencies_parsed_at
    assert_equal 'README.md', @repo.metadata.dig('files', 'readme')
    refute @repo.files_changed?
  end

  test 'a first sync and a later push after a month both check tags' do
    @repo.update_column(:tags_last_synced_at, nil)
    SyncExtraDetailsWorker.new.perform(@repo.id)
    assert_requested @tags, times: 1

    assert @repo.reload.tags_last_synced_at

    @repo.update_columns(files_changed: true, pushed_at: Time.current, tags_last_synced_at: 1.month.ago - 1.minute)
    SyncExtraDetailsWorker.new.perform(@repo.id)
    assert_requested @tags, times: 2
  end

  test 'another push retries a GraphQL error even when releases succeeded' do
    @repo.update_column(:tags_last_synced_at, nil)
    stub_request(:post, 'https://api.github.com/graphql').to_return(headers: { 'Content-Type' => 'application/json' }, body: { errors: [{ message: 'Unavailable' }] }.to_json)
    Hosts::Github.any_instance.stubs(:fetch_releases).returns([[], true])

    SyncExtraDetailsWorker.new.perform(@repo.id)
    assert_nil @repo.reload.tags_last_synced_at
    @repo.update_columns(files_changed: true, pushed_at: Time.current)
    SyncExtraDetailsWorker.new.perform(@repo.id)
    assert_requested @tags, times: 2
  end

  test 'an ignored release error leaves tags due for the next push' do
    @repo.update_column(:tags_last_synced_at, nil)
    stub_request(:post, 'https://api.github.com/graphql').to_return(
      headers: { 'Content-Type' => 'application/json' },
      body: { data: { repository: { refs: { nodes: [], pageInfo: { hasNextPage: false } } } } }.to_json
    )
    releases = stub_request(:get, "https://api.github.com/repos/#{@repo.full_name}/releases")
      .with(query: { per_page: '100' }).to_return(status: 502).then.to_return(headers: { 'Content-Type' => 'application/json' }, body: '[]')

    SyncExtraDetailsWorker.new.perform(@repo.id)
    assert_nil @repo.reload.tags_last_synced_at
    @repo.update_columns(files_changed: true, pushed_at: Time.current)
    SyncExtraDetailsWorker.new.perform(@repo.id)
    assert_requested releases, times: 2
    assert @repo.reload.tags_last_synced_at
  end

  test 'a recent check does not suppress GitLab tags on a push' do
    repo = create(:gitlab_repository, files_changed: true, pushed_at: 1.hour.ago,
                  dependencies_parsed_at: Time.current, tags_last_synced_at: 1.day.ago)
    Hosts::Gitlab.any_instance.stubs(:get_file_list).returns([])
    Hosts::Gitlab.any_instance.expects(:download_tags).with(repo).returns(true)

    SyncExtraDetailsWorker.new.perform(repo.id)
  end

  test 'a forced sync checks tags even after a recent check' do
    @repo.sync_extra_details(force: true)
    assert_requested @tags, times: 1
  end
end
