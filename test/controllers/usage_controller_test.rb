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

  test "filtering paginates visible repositories and shows matching current declarations" do
    ENV["CLICKHOUSE_HTML_USAGE"] = "npm"
    create(:package_usage)
    host = create(:github_host)
    hidden, first, second = %w[private first second].map do |name|
      create(:repository, host: host, full_name: "org/#{name}", private: name == "private")
    end
    manifest = create(:manifest, repository: first)
    create(:dependency, manifest: manifest, repository: first, requirements: "^4")
    create(:dependency, manifest: manifest, repository: first, kind: "development", requirements: "^3")
    create(:dependency, manifest: create(:manifest, repository: first, kind: "lockfile"), repository: first, requirements: "4.0")
    client = mock
    ClickhouseClient.stubs(:from_env).returns(client)
    client.expects(:query).twice.with { |sql, filters|
      sql.include?("ORDER BY name_rank ASC") && filters[:mask] == 4 && filters[:host_id] == host.id &&
        filters[:language] == "Ruby" && filters[:fork] == 0 && filters[:archived] == 0 && filters[:stars] == 3
    }.returns([hidden, first, second].map { |repo| { "id" => repo.id } })
    get usage_url("npm", "lodash"), params: { kind: "runtime", file_kind: "manifest", language: "Ruby",
      host_name: "github.com", sort: "full_name", order: "asc", archived: "false", fork: "false", min_stars: 3, per_page: 1 }
    assert_response :success
    assert_select "form[method=get] select[name=kind] option[selected][value=runtime]"
    assert_no_match(/matching repositor/, response.body)
    assert_select ".repository", count: 1
    assert_select "#repository_#{first.id} li", count: 1, text: /\^4.*package.json/
    next_url = css_select("a[href*='page=2']").first["href"]
    get next_url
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

  test "development lockfiles show only matching declarations and retain repositories missing current rows" do
    ENV["CLICKHOUSE_HTML_USAGE"] = "*"
    create(:package_usage)
    first, second = create_list(:repository, 2, private: false)
    lock = create(:manifest, repository: first, kind: "lockfile", filepath: "yarn.lock")
    create(:dependency, repository: first, manifest: lock, kind: "development", requirements: "4.1")
    create(:dependency, repository: first, manifest: lock, kind: "runtime", requirements: "4.2")
    client = mock
    ClickhouseClient.stubs(:from_env).returns(client)
    client.expects(:query).with { |sql, filters| sql.include?("SELECT id") && filters[:mask] == 32 }.returns([{ "id" => first.id }, { "id" => second.id }])
    get usage_url("npm", "lodash"), params: { kind: "development", file_kind: "lockfile" }
    assert_response :success
    assert_select "#repository_#{first.id} li", count: 1, text: /4\.1.*yarn.lock/
    assert_select "#repository_#{second.id}"
    assert_select "#repository_#{second.id} li", count: 0
  end

  test "each visible repository gets up to five matching declarations and its own overflow notice" do
    ENV["CLICKHOUSE_HTML_USAGE"] = "*"
    create(:package_usage)
    large, exact = create_list(:repository, 2, private: false)
    [large, exact].zip([9, 5]).each do |repo, size|
      create(:dependency, repository: repo, manifest: create(:manifest, repository: repo), kind: "development")
      size.times do |i|
        manifest = create(:manifest, repository: repo, filepath: "pkg#{i}/package.json")
        create(:dependency, repository: repo, manifest: manifest)
      end
    end
    client = mock
    ClickhouseClient.stubs(:from_env).returns(client)
    client.expects(:query).once.returns([large, exact].map { |repo| { "id" => repo.id } })

    fetched = []
    record_rows = lambda do |event|
      fetched << event.payload[:row_count] if event.payload[:sql].include?('FROM "dependencies"')
    end
    ActiveSupport::Notifications.subscribed(record_rows, "sql.active_record") do
      get usage_url("npm", "lodash"), params: { kind: "runtime" }
    end
    assert_equal [11], fetched
    assert_response :success
    [large, exact].each do |repo|
      assert_select "#repository_#{repo.id} li", count: 5
      assert_select "#repository_#{repo.id} li", text: /pkg4\/package.json/
    end
    assert_select "#repository_#{large.id} p", text: /Showing the first 5/
    assert_no_match(/Showing the first/, css_select("#repository_#{exact.id}").first.text)
    assert_no_match(/pkg5/, response.body)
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
    ClickhouseClient.stubs(:from_env).raises(ClickhouseClient::Error)
    get usage_url("npm", "lodash"), params: { kind: "development" }
    assert_response :service_unavailable
    assert_includes response.body, "temporarily unavailable"
    assert_nil response.headers["CDN-Cache-Control"]
    assert_includes response.headers["Cache-Control"], "no-store"
  end
end
