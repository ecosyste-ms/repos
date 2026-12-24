require "test_helper"

class UsageControllerTest < ActionDispatch::IntegrationTest
  test "should get index" do
    get usage_index_url
    assert_response :success
  end

  test "should get ecosystem" do
    PackageUsage.create!(ecosystem: 'npm', name: 'lodash', key: "npm:lodash", dependents_count: 1)
    get ecosystem_usage_url('npm')
    assert_response :success
  end


  test "should get show" do
    PackageUsage.create!(ecosystem: 'npm', name: 'lodash', key: "npm:lodash", dependents_count: 1)
    get usage_url('npm', 'lodash')
    assert_response :success
  end

  test "show renders a dependency row" do
    PackageUsage.create!(ecosystem: 'npm', name: 'lodash', key: "npm:lodash", dependents_count: 1)
    repository = create(:repository)
    manifest = create(:manifest, repository: repository)
    create(:dependency, repository: repository, manifest: manifest, ecosystem: 'npm', package_name: 'lodash', requirements: '^4.17.0')
    get usage_url('npm', 'lodash')
    assert_response :success
    assert_select "#repository_#{repository.id}"
    assert_select 'li', text: /\^4\.17\.0/
  end

  test "show returns an empty page beyond the pagination cap" do
    PackageUsage.create!(ecosystem: 'npm', name: 'lodash', key: "npm:lodash", dependents_count: 1)
    get usage_url('npm', 'lodash', page: UsageController::MAX_PAGES + 1)
    assert_response :success
    assert_equal 0, assigns(:dependencies).size
  end

  setup do
    @previous_flag = ENV.delete("CLICKHOUSE_HTML_USAGE")
  end

  teardown do
    ENV["CLICKHOUSE_HTML_USAGE"] = @previous_flag
  end

  test "filtering paginates visible repository cards without querying declarations" do
    ENV["CLICKHOUSE_HTML_USAGE"] = "npm"
    create(:package_usage)
    host = create(:github_host)
    hidden, first, second = %w[private first second].map do |name|
      create(:repository, host: host, full_name: "org/#{name}", private: name == "private")
    end
    client = mock
    ClickhouseClient.stubs(:from_env).returns(client)
    client.expects(:query).twice.with { |sql, filters|
      sql.include?("ORDER BY name_rank ASC") && filters[:mask] == 4 && filters[:host_id] == host.id &&
        filters[:language] == "Ruby" && filters[:fork] == 0 && filters[:archived] == 0 && filters[:stars] == 3
    }.returns([hidden, first, second].map { |repo| { "id" => repo.id } })
    assert_no_queries_match(/(?:FROM|JOIN) "(?:dependencies|manifests)"/i) do
      get usage_url("npm", "lodash"), params: { kind: "runtime", file_kind: "manifest", language: "Ruby",
        host_name: "github.com", sort: "full_name", order: "asc", archived: "false", fork: "false", min_stars: 3, per_page: 1 }
    end
    assert_response :success
    assert_select "form[method=get] select[name=kind] option[selected][value=runtime]"
    assert_no_match(/matching repositor/, response.body)
    assert_select ".repository", count: 1
    assert_select "#repository_#{first.id}"
    next_url = css_select("a[href*='page=2']").first["href"]
    assert_no_queries_match(/(?:FROM|JOIN) "(?:dependencies|manifests)"/i) { get next_url }
    assert_response :success
    assert_select ".repository", count: 1
    assert_select "#repository_#{second.id}"
  end

  test "the form lets each sort use its default direction" do
    ENV["CLICKHOUSE_HTML_USAGE"] = "*"
    create(:package_usage)
    client = mock
    ClickhouseClient.stubs(:from_env).returns(client)
    { nil => "stargazers_count DESC", "full_name" => "name_rank ASC", "created_at" => "created_at DESC",
      "pushed_at" => "pushed_at DESC", "updated_at" => "updated_at DESC", "forks_count" => "forks_count DESC" }.each do |sort, ordering|
      client.expects(:query).with { |sql, _| sql.include?("ORDER BY #{ordering} NULLS LAST") }.returns([])
      get usage_url("npm", "lodash"), params: { sort: sort, order: "" }.compact
      assert_response :success
      assert_select "select[name=order] option:first-child[value='']", text: "Default"
      assert_select "select[name=order] option[selected][value=desc]", count: 0
    end
  end

  test "development lockfile filters use only the snapshot for dependency information" do
    ENV["CLICKHOUSE_HTML_USAGE"] = "*"
    create(:package_usage)
    repo = create(:repository, private: false, language: "Ruby", stargazers_count: 12)
    lock = create(:manifest, repository: repo, kind: "lockfile", filepath: "yarn.lock")
    create(:dependency, repository: repo, manifest: lock, kind: "development", requirements: "4.1")
    client = mock
    ClickhouseClient.stubs(:from_env).returns(client)
    client.expects(:query).with { |sql, filters| sql.include?("SELECT id") && filters[:mask] == 32 }.returns([{ "id" => repo.id }])
    assert_no_queries_match(/(?:FROM|JOIN) "(?:dependencies|manifests)"/i) do
      get usage_url("npm", "lodash"), params: { kind: "development", file_kind: "lockfile" }
    end
    assert_response :success
    assert_select "#repository_#{repo.id} p", text: /Ruby.*12 stars/
    assert_select "#repository_#{repo.id} li", count: 0
    assert_no_match(/yarn\.lock/, response.body)
  end

  test "a snapshot with only private repositories has an empty visible list" do
    ENV["CLICKHOUSE_HTML_USAGE"] = "*"
    create(:package_usage)
    repo = create(:repository, private: true)
    client = mock
    ClickhouseClient.stubs(:from_env).returns(client)
    client.expects(:query).with { |sql, _| sql.include?("SELECT id") }.returns([{ "id" => repo.id }])
    get usage_url("npm", "lodash")
    assert_response :success
    assert_no_match(/matching repositor/, response.body)
    assert_select ".repository", count: 0
    assert_select "p", text: "No visible repositories on this page."
  end

  test "unknown hosts return an empty filtered page without a global lookup" do
    ENV["CLICKHOUSE_HTML_USAGE"] = "*"
    create(:package_usage)
    ClickhouseClient.stubs(:from_env).returns(mock)
    get usage_url("npm", "lodash"), params: { host_name: "unknown.example", page: 2 }
    assert_response :success
    assert_select "p", text: "No visible repositories on this page."
    assert_select ".repository", count: 0
  end

  test "invalid filters and deep pages are refused before querying" do
    ENV["CLICKHOUSE_HTML_USAGE"] = "*"
    create(:package_usage)
    ClickhouseClient.expects(:from_env).never
    [{ page: 101 }, { sort: "bad" }, { fork: "invalid" }, { language: ["x"] }, { min_stars: -1 }].each do |options|
      get usage_url("npm", "lodash"), params: options
      assert_response :bad_request
      assert_nil response.headers["CDN-Cache-Control"]
      assert_includes response.headers["Cache-Control"], "no-store"
    end
  end

  test "an unavailable snapshot does not return cached unfiltered results" do
    ENV["CLICKHOUSE_HTML_USAGE"] = "*"
    create(:package_usage)
    client = mock
    ClickhouseClient.stubs(:from_env).returns(client)
    client.expects(:query).once.raises(Faraday::TimeoutError)
    get usage_url("npm", "lodash"), params: { kind: "development" }
    assert_response :service_unavailable
    assert_includes response.body, "temporarily unavailable"
    assert_nil response.headers["CDN-Cache-Control"]
    assert_includes response.headers["Cache-Control"], "no-store"
  end
end
