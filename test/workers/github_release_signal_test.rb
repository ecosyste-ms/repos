require 'test_helper'

class GithubReleaseSignalTest < ActiveSupport::TestCase
  setup do
    @repo = create(:github_repository)
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil)
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    date = '2026-12-16T20:34:57Z'
    @node = { databaseId: 42, publishedAt: date, updatedAt: date }
    @release = { id: 42, tag_name: 'v1', created_at: date, published_at: date, updated_at: date, assets: [] }
    @page = { refs: { nodes: [], pageInfo: { hasNextPage: false } }, releases: { totalCount: 1, nodes: [@node] } }
    @headers = { 'Content-Type' => 'application/json' }
    stub_request(:post, 'https://api.github.com/graphql').with { |request|
      JSON.parse(request.body)['query'].include?('databaseId publishedAt updatedAt')
    }.to_return do
      { headers: @headers, body: { data: { "r#{@repo.id}" => @page } }.to_json }
    end
    @rest = stub_request(:get, "https://api.github.com/repos/#{@repo.full_name}/releases")
      .with(query: { per_page: '100' }).to_return { { headers: @headers, body: [@release].to_json } }
  end

  def check_tags
    DownloadGithubTagsWorker.new.perform([@repo.id])
  end

  test 'unchanged releases still import new tags and hits do not extend the refresh interval' do
    check_tags
    assert_equal '42', @repo.releases.sole.uuid
    @page[:refs][:nodes] << { name: 'v2', target: { __typename: 'Commit', oid: 'abc' } }
    travel 6.days do
      check_tags
      assert_equal 'v2', @repo.tags.sole.name
      assert_in_delta Time.current, @repo.reload.tags_last_synced_at, 1
      assert_requested @rest, times: 1
    end
    travel 8.days do
      @release[:assets] = [{ id: 17, download_count: 123 }]
      check_tags
      assert_requested @rest, times: 2
      assert_equal 123, @repo.releases.reload.sole.assets.first['download_count']
    end
  end

  test 'changed, incomplete and deleted release signals fetch REST again' do
    check_tags
    @node[:databaseId] = 43
    check_tags
    @node[:databaseId] = 42
    @node.delete(:updatedAt)
    check_tags
    @page[:releases] = { totalCount: 0, nodes: [] }
    stub_request(:get, "https://api.github.com/repos/#{@repo.full_name}/releases")
      .with(query: { per_page: '100' }).to_return(headers: @headers, body: '[]')
    check_tags
    assert_requested @rest, times: 4
    assert_empty @repo.releases
  end

  test 'a change to an older release count or the latest edit forces a refresh' do
    check_tags
    @page[:releases][:totalCount] = 2
    check_tags
    @page[:releases][:totalCount] = 1
    @node[:updatedAt] = '2026-12-17T00:00:00Z'
    check_tags
    check_tags
    assert_requested @rest, times: 4
  end

  test 'a matching signal cannot hide missing or replaced releases after an overlapping sync' do
    older = @release.merge(id: 41, tag_name: 'v0', created_at: '2026-11-01T00:00:00Z')
    @page[:releases][:totalCount] = 2
    stub_request(:get, "https://api.github.com/repos/#{@repo.full_name}/releases")
      .with(query: { per_page: '100' }).to_return(headers: @headers, body: [@release, older].to_json)
    check_tags
    @repo.releases.where(uuid: '42').delete_all
    check_tags
    assert_equal %w[41 42], @repo.releases.order(:uuid).pluck(:uuid)

    @repo.releases.where(uuid: '41').update_all(uuid: '40')
    check_tags
    assert_equal %w[41 42], @repo.releases.order(:uuid).pluck(:uuid)
    check_tags
    assert_requested @rest, times: 3
  end

  test 'a capped REST response cannot suppress the next download' do
    url = "https://api.github.com/repos/#{@repo.full_name}/releases?per_page=100"
    stub_request(:get, url).to_return(headers: @headers.merge('Link' => %(<#{url}>; rel="next")), body: [@release].to_json)
    @page[:releases][:totalCount] = 10
    2.times { check_tags }
    assert_requested @rest, times: 20
  end
end
