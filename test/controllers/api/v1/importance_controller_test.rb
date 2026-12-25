require "test_helper"

class ApiV1ImportanceControllerTest < ActionDispatch::IntegrationTest
  setup do
    @host = create(:github_host)
    @repository = create(:github_repository, host: @host, private: false)
    @path = api_v1_repository_importance_path(@host, @repository.full_name)
    @client = mock
    ClickhouseClient.stubs(:from_env).returns(@client)
  end

  def row(repository)
    { "repository_id" => repository.id.to_s, "critical" => 1, "interesting" => 1, "top_one" => 0,
      "reasons" => 7, "attention_percent" => nil, "package_percent" => 0,
      "score_rank" => "4000000", "observed" => "2026-12-25" }
  end

  test "repository breakdown preserves overlapping reasons, nulls and zero percentiles" do
    @client.expects(:query).with(anything, database: "repos_importance", id: @repository.id).returns([row(@repository)])
    get @path
    assert_response :success
    assert_equal @repository.id, response.parsed_body["repository_id"]
    assert_equal({
      "critical" => true, "interesting" => true, "top_one_percent" => false,
      "critical_reasons" => %w[critical_package top_package_usage multiple_distribution_families],
      "attention_percent" => nil, "package_usage_percent" => 0, "global_rank" => 4000000, "observed_on" => "2026-12-25"
    }, response.parsed_body.fetch("importance"))
  end

  test "a public repository outside the snapshot has no classification" do
    @client.expects(:query).returns([])
    get @path
    assert_response :success
    assert_nil response.parsed_body.fetch("importance")
  end

  test "previous names redirect only while the repository is visible" do
    @repository.update!(full_name: "testuser/renamed")
    get @path
    assert_response :moved_permanently
    assert_redirected_to api_v1_repository_importance_path(@host, @repository.full_name)

    @repository.update!(private: true)
    get @path
    assert_response :not_found
  end

  test "host aliases redirect to the canonical importance URL" do
    get "/api/v1/importance/github.com/#{@repository.full_name}"
    assert_response :moved_permanently
    assert_redirected_to @path
  end

  test "importance accepts nested repository names with dots" do
    host = create(:gitlab_host, name: "gitlab.example.org")
    repo = create(:repository, host: host, full_name: "group/sub/project.rb", private: false)
    @client.expects(:query).with(anything, database: "repos_importance", id: repo.id).returns([row(repo)])
    get "/api/v1/importance/gitlab.example.org/group/sub/project.rb"
    assert_response :success
    assert_equal repo.id, response.parsed_body["repository_id"]
  end

  test "repositories named importance keep conditional requests and rename redirects" do
    repo = create(:repository, host: @host, full_name: "org/importance")
    path = "/api/v1/hosts/GitHub/repositories/org/importance"
    get path
    assert_response :success
    assert_equal repo.id, response.parsed_body["id"]
    get path, headers: { "If-Modified-Since" => repo.reload.updated_at.httpdate }
    assert_response :not_modified

    repo.update!(full_name: "org/renamed")
    get path
    assert_redirected_to api_v1_host_repository_path(@host, repo.full_name)
  end

  test "list keeps rank order and pagination while excluding invisible repositories" do
    other = create(:repository, private: false)
    hidden = create(:hidden_repository, host: @host, private: false)
    create(:hidden_owner, host: @host)
    rows = [other, hidden, @repository, create(:repository)].map { |repo| row(repo) }
    @client.expects(:query).with(anything, { database: "repos_importance", limit: 4, offset: 3 }).returns(rows)
    get api_v1_importance_path(page: 2, per_page: 3)
    assert_response :success
    assert_equal [other.id, @repository.id], response.parsed_body.pluck("repository_id")
    assert_equal api_v1_host_repository_url(@host, @repository), response.parsed_body.last.fetch("repository_url")
    assert_includes response.headers["Link"], "page=3"
    get api_v1_repository_importance_path(@host, hidden.full_name)
    assert_response :not_found
  end

  test "group routes select their own rankings" do
    { "critical" => "critical", "interesting" => "interesting", "top" => "top_one" }.each do |group, column|
      @client.expects(:query).with(regexp_matches(/WHERE #{column}\b/), anything).returns([])
      get "/api/v1/importance/#{group}"
      assert_response :success
      assert_equal [], response.parsed_body
    end
  end

  test "a query parameter cannot change the group selected by the route" do
    @client.expects(:query).with(regexp_matches(/WHERE 1\b/), anything).returns([])
    get api_v1_importance_path(group: "critical")
    assert_response :success
  end

  test "invalid pages do not query the snapshot" do
    [{ page: 101 }, { page: 0 }, { per_page: 0 }, { page: ["2"] }].each do |params|
      get api_v1_importance_path, params: params
      assert_response :bad_request
    end
  end

  test "the final accessible page does not link to page 101" do
    @client.expects(:query).returns([row(@repository), row(@repository)])
    get api_v1_top_importance_path(page: 100, per_page: 1)
    assert_response :success
    refute_includes response.headers["Link"], 'rel="next"'
  end

  test "missing ClickHouse configuration returns an uncached error" do
    ClickhouseClient.expects(:from_env).raises(KeyError, "key not found: CLICKHOUSE_URL")
    get @path
    assert_response :service_unavailable
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_nil response.headers["CDN-Cache-Control"]
  end

  test "outages return uncached errors" do
    @client.expects(:query).twice.raises(ClickhouseClient::Error)
    [@path, api_v1_importance_path].each do |path|
      get path
      assert_response :service_unavailable
      assert_includes response.headers["Cache-Control"], "no-store"
      assert_nil response.headers["CDN-Cache-Control"]
    end
  end
end
