require 'test_helper'

class ApiV1TagsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @host = Host.create(name: 'GitHub', url: 'https://github.com', kind: 'github')
    @repository = @host.repositories.create(full_name: 'ecosyste-ms/repos', created_at: Time.now, updated_at: Time.now)
    @tag = @repository.tags.create(name: '1.0.0', sha: 'deadbeef')
  end

  test 'list tags for a repository' do
    get api_v1_host_repository_tags_path(host_id: @host.name, repository_id: @repository.full_name)
    assert_response :success
    assert_template 'tags/index', file: 'repositories/tags.json.jbuilder'
    
    actual_response = JSON.parse(@response.body)

    assert_equal actual_response.length, 1
  end

  test 'tags include the url of their linked release' do
    release = @repository.releases.create!(tag_name: @tag.name, uuid: '1')
    unreleased_tag = @repository.tags.create!(name: '2.0.0', sha: 'feedface')
    @repository.link_releases_to_tags

    get api_v1_host_repository_tags_path(host_id: @host.name, repository_id: @repository.full_name)
    assert_response :success

    actual_response = JSON.parse(@response.body).index_by { |tag| tag['name'] }
    assert_equal api_v1_host_repository_release_url(@host, @repository, release), actual_response[@tag.name]['release_url']
    assert_nil actual_response[unreleased_tag.name]['release_url']
  end

  test 'tag listings preload release links without bodies or assets' do
    release = @repository.releases.create!(tag: @tag, tag_name: 'v1.0.0', uuid: '1',
      body: 'Release notes', assets: [{ 'name' => 'source.zip' }])

    get api_v1_host_repository_tags_path(@host, @repository)
    assert_response :success
    assert_equal api_v1_host_repository_release_url(@host, @repository, release), response.parsed_body.sole['release_url']
    linked = assigns(:tags).sole.release
    refute linked.has_attribute?(:body)
    refute linked.has_attribute?(:assets)

    assert_no_queries_match(/FROM "releases"/) do
      get api_v1_host_repository_tags_path(@host, @repository), headers: { 'If-None-Match' => response.headers['ETag'] }
    end
    assert_response :not_modified
  end

  test 'invalid tag sort falls back to published at descending' do
    @tag.update!(published_at: 2.days.ago)
    newer_tag = @repository.tags.create!(name: '2.0.0', sha: 'feedface', published_at: 1.day.ago)

    get api_v1_host_repository_tags_path(host_id: @host.name, repository_id: @repository.full_name), params: { sort: 'cast(uuid as integer)' }
    assert_response :success

    actual_response = JSON.parse(@response.body)

    assert_equal [newer_tag.name, @tag.name], actual_response.pluck('name')
  end

  test 'published_at sort puts undated tags last and matches the index ordering' do
    @tag.update!(published_at: 2.days.ago)
    newer = @repository.tags.create!(name: '2.0.0', sha: 'feedface', published_at: 1.day.ago)
    undated = @repository.tags.create!(name: '3.0.0', sha: 'cafebabe')

    sql = capture_ordered_tags_query
    assert_match(/ORDER BY tags\.published_at DESC NULLS LAST/i, sql)
    assert_equal [newer.name, @tag.name, undated.name], JSON.parse(@response.body).pluck('name')
  end

  test 'unindexed sort columns fall back to published_at' do
    sql = capture_ordered_tags_query(sort: 'id', order: 'asc')
    assert_match(/ORDER BY tags\.published_at DESC NULLS LAST/i, sql)
  end

  def capture_ordered_tags_query(params = {})
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] if payload[:sql] =~ /FROM "tags".*ORDER BY/im }
    ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') do
      get api_v1_host_repository_tags_path(host_id: @host.name, repository_id: @repository.full_name), params: params
    end
    assert_response :success
    assert_equal 1, queries.size, queries.inspect
    queries.first
  end

  test 'falls back to repository show when full_name ends in tags' do
    repo = @host.repositories.create!(full_name: 'group/subgroup/tags', created_at: Time.now, updated_at: Time.now)

    get "/api/v1/hosts/#{@host.name}/repositories/#{repo.full_name}"
    assert_response :success

    body = JSON.parse(@response.body)
    assert_equal 'group/subgroup/tags', body['full_name']
  end

  test 'still 404s when neither the shorter nor the full path exists' do
    Host.any_instance.expects(:sync_repository_async).with('missing/owner')

    get api_v1_host_repository_tags_path(host_id: @host.name, repository_id: 'missing/owner')
    assert_response :not_found
  end
  test 'deleting a linked release invalidates the cached tag responses' do
    @repository.releases.create!(tag_name: @tag.name, uuid: '1')
    @repository.releases.create!(tag_name: 'unlinked', uuid: '2')
    @repository.link_releases_to_tags
    show_path = api_v1_host_repository_tag_path(host_id: @host.name, repository_id: @repository.full_name, id: @tag.name)
    index_path = api_v1_host_repository_tags_path(host_id: @host.name, repository_id: @repository.full_name)

    get show_path
    show_etag = @response.headers['ETag']
    assert_not_nil JSON.parse(@response.body)['release_url']
    get index_path
    index_etag = @response.headers['ETag']

    Hosts::Github.any_instance.stubs(:fetch_releases).returns([[
      { uuid: 2, tag_name: 'unlinked', immutable: false, last_synced_at: Time.current }
    ], true])
    @repository.download_releases

    get show_path, headers: { 'If-None-Match' => show_etag }
    assert_response :success
    assert_nil JSON.parse(@response.body)['release_url']

    get index_path, headers: { 'If-None-Match' => index_etag }
    assert_response :success
    assert_nil JSON.parse(@response.body).first['release_url']
  end
end
