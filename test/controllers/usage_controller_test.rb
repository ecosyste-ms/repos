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
    assert_select "aside form[method=get] select[name=kind] option[selected][value=runtime]"
    assert_no_match(/matching repositor/, response.body)
    assert_select ".repository", count: 1
    assert_select "#repository_#{first.id}"
    next_url = css_select("a[href*='page=2']").first["href"]
    assert_no_queries_match(/(?:FROM|JOIN) "(?:dependencies|manifests)"/i) { get next_url }
    assert_response :success
    assert_select ".repository", count: 1
    assert_select "#repository_#{second.id}"
  end

  test "the sidebar filters an exact requirement on the same declaration across pages" do
    ENV["CLICKHOUSE_HTML_USAGE"] = "npm"
    host = create(:github_host)
    repos = 2.times.map { create(:repository, host: host, private: false) }
    value = ">=1.0, <2.0"
    client = mock
    ClickhouseClient.stubs(:from_env).returns(client)
    client.expects(:query).twice.with { |sql, filters|
      sql.include?("arrayExists") && sql.include?("d.kind") && sql.include?("d.manifest_kind") &&
        filters[:req0] == value.unpack1("H*") && filters[:kind] == "runtime" && filters[:file_kind] == "manifest"
    }.returns(repos.map { |repo| { "id" => repo.id } })
    get usage_url("npm", "@scope/ui"), params: { requirement: value, kind: "runtime", file_kind: "manifest", per_page: 1 }
    assert_response :success
    input = css_select("aside input[name=requirement]").sole
    assert_equal value, input["value"]
    assert_equal api_v1_usage_requirements_path("npm", "@scope/ui", clickhouse: true), input["data-requirements-url"]
    get css_select("a[href*='page=2']").first["href"]
    assert_response :success
    assert_select "#repository_#{repos.last.id}"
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
    [{ page: 101 }, { sort: "bad" }, { fork: "invalid" }, { language: ["x"] }, { requirement: ["x"] }, { min_stars: -1 }].each do |options|
      get usage_url("npm", "lodash"), params: options
      assert_response :bad_request
      assert_nil response.headers["CDN-Cache-Control"]
      assert_includes response.headers["Cache-Control"], "no-store"
    end
  end

  test "a ClickHouse-only package can recover from a timeout without saving a usage" do
    ENV["CLICKHOUSE_HTML_USAGE"] = "pypi"
    repo = create(:repository, private: false)
    client = mock
    ClickhouseClient.stubs(:from_env).returns(client)
    client.expects(:query).twice.with { |sql, bindings|
      sql.include?("ORDER BY stargazers_count DESC") && bindings[:package] == "pnps" && bindings[:mask] == 4
    }.raises(Faraday::TimeoutError).then.returns([{ "id" => repo.id }])
    assert_no_difference "PackageUsage.count" do
      get usage_url("pypi", "pnps"), params: { kind: "runtime", file_kind: "manifest" }
    end
    assert_response :success
    assert_select "h1", text: /pnps/
    assert_select "#repository_#{repo.id}"
  end

  test "empty filtered and later pages stay valid for a ClickHouse-only package" do
    ENV["CLICKHOUSE_HTML_USAGE"] = "*"
    repo = create(:repository, private: false)
    client = mock
    ClickhouseClient.stubs(:from_env).returns(client)
    client.expects(:query).with { |_, bindings| bindings[:language] == "Ruby" }.returns([])
    client.expects(:query).with { |sql, bindings|
      sql.include?("ORDER BY stargazers_count DESC") && !bindings.key?(:language)
    }.returns([{ "id" => repo.id }])
    client.expects(:query).times(3).with { |sql, bindings|
      sql.include?("ORDER BY id ASC") && !bindings.key?(:language)
    }.returns([{ "id" => repo.id }])
    [{ language: "Ruby" }, { page: 2 }, { host_name: "unknown.example" }].each do |filters|
      get usage_url("pypi", "pnps"), params: filters
      assert_response :success
      assert_select "p", text: "No visible repositories on this page."
      assert_select "#repository_#{repo.id}", count: 0
    end
    assert_empty PackageUsage.all
  end

  test "the visibility check can spend the listing's unused retry" do
    ENV["CLICKHOUSE_HTML_USAGE"] = "*"
    repo = create(:repository, private: false)
    client = mock
    ClickhouseClient.expects(:from_env).once.returns(client)
    client.expects(:query).with { |_, params| params[:language] == "Ruby" }.returns([])
    client.expects(:query).twice.with { |_, params| !params.key?(:language) && params[:package] == "pnps" }
      .raises(Faraday::TimeoutError).then.returns([{ "id" => repo.id }])
    get usage_url("pypi", "pnps"), params: { language: "Ruby" }
    assert_response :success
    assert_select "p", text: "No visible repositories on this page."
    assert_select "#repository_#{repo.id}", count: 0
  end

  test "the visibility check cannot retry after the main listing has retried" do
    ENV["CLICKHOUSE_HTML_USAGE"] = "*"
    client = mock
    ClickhouseClient.expects(:from_env).once.returns(client)
    client.expects(:query).twice.with { |_, params| params[:language] == "Ruby" }
      .raises(Faraday::TimeoutError).then.returns([])
    client.expects(:query).once.with { |_, params| !params.key?(:language) }.raises(Faraday::TimeoutError)
    get usage_url("pypi", "pnps"), params: { language: "Ruby" }
    assert_response :service_unavailable
    assert_includes response.headers["Cache-Control"], "no-store"
  end

  test "missing and private-only packages remain missing without usage records" do
    ENV["CLICKHOUSE_HTML_USAGE"] = "pypi"
    hidden = create(:repository, private: true)
    client = mock
    ClickhouseClient.expects(:from_env).twice.returns(client)
    client.expects(:query).twice.returns([]).then.returns([{ "id" => hidden.id }])
    %w[absent hidden].each do |name|
      get usage_url("pypi", name)
      assert_response :not_found
    end
    %w[PyPI npm].each do |ecosystem|
      get usage_url(ecosystem, "absent")
      assert_response :not_found
    end
  end

  test "an unavailable snapshot does not return cached unfiltered results" do
    ENV["CLICKHOUSE_HTML_USAGE"] = "*"
    create(:package_usage)
    client = mock
    ClickhouseClient.stubs(:from_env).returns(client)
    client.expects(:query).twice.raises(Faraday::TimeoutError)
    get usage_url("npm", "lodash"), params: { kind: "development" }
    assert_response :service_unavailable
    assert_includes response.body, "temporarily unavailable"
    assert_nil response.headers["CDN-Cache-Control"]
    assert_includes response.headers["Cache-Control"], "no-store"
  end
end
