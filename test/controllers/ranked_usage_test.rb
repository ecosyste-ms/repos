require "test_helper"

class RankedUsageTest < ActionDispatch::IntegrationTest
  setup do
    @previous = ENV["CLICKHOUSE_USAGE_RANKINGS"]
    ENV["CLICKHOUSE_USAGE_RANKINGS"] = "true"
    @client = mock
    ClickhouseClient.stubs(:from_env).returns(@client)
    @generation = SecureRandom.uuid
    @counts = [{ "generation" => @generation, "ecosystem" => "npm", "packages" => "10001" }]
    create(:package_usage, name: "stale", dependents_count: 99999)
  end

  teardown do
    ENV["CLICKHOUSE_USAGE_RANKINGS"] = @previous
  end

  def expect_counts(times)
    @client.expects(:query).times(times).with { |sql| sql.include?("GROUP BY generation, ecosystem") }.returns(@counts)
  end

  test "both indexes show snapshot totals without reading package usages" do
    expect_counts(2)
    assert_no_queries_match(/FROM "package_usages"/) do
      get usage_index_url
      assert_response :success
      assert_select "a[href=?]", ecosystem_usage_path("npm"), text: "npm"
      assert_includes response.body, "10,001 packages"
      get api_v1_usage_index_url
      assert_response :success
      assert_equal [["npm", 10001]], response.parsed_body.map { |row| row.values_at("name", "packages_count") }
    end
  end

  test "HTML and API agree on the last alphabetical page beyond the old cap" do
    expect_counts(2)
    @client.expects(:query).twice.with { |sql, args|
      sql.include?("ORDER BY name_rank") && args == { generation: @generation, ecosystem: "npm", first: 10001, last: 10001 }
    }.returns([{ "package_name" => "@org/pkg", "dependents_count" => "13" }])
    filters = { page: 10001, sort: "name", per_page: 1 }
    assert_no_queries_match(/FROM "package_usages"/) do
      get ecosystem_usage_url("npm"), params: filters
      assert_response :success
      assert_select "li.list-group-item a", text: "@org/pkg"
      assert_includes response.body, "13 dependent repositories"
      assert_select "a[href*='page=10000'][href*='sort=name']"
      get api_v1_ecosystem_usage_url("npm"), params: filters
      assert_response :success
      assert_equal ["10001", "10001"], response.headers.values_at("Total-Count", "Total-Pages")
      assert_includes response.headers["Link"], 'rel="prev"'
      assert_not_includes response.headers["Link"], 'rel="next"'
      row = response.parsed_body.sole
      assert_equal ["@org/pkg", 13], row.values_at("name", "dependents_count")
      @client.expects(:query).with { |sql, args| sql.include?("FROM dependent_repositories") && args[:package] == "@org/pkg" }
        .returns([{ "total" => "13" }])
      get row.fetch("package_usage_url")
      assert_response :success
      assert_equal row, response.parsed_body
    end
  end

  test "ranked pages skip multiline names and preserve punctuation and ranks" do
    expect_counts(2)
    names = ["#ansi-styles", "-", "@scope/pkg", "bad\rname", "bad\tname", "invalid\nfragment", "valid"]
    rows = names.map do |name|
      { "package_name" => name, "dependents_count" => 1 }
    end
    @client.expects(:query).twice.with { |sql, _| sql.include?("ORDER BY name_rank") }.returns(rows)
    filters = { sort: "name", per_page: names.size }

    get ecosystem_usage_url("npm"), params: filters
    assert_response :success
    assert_select "li.list-group-item a" do |links|
      assert_equal names.excluding("invalid\nfragment"), links.map(&:text)
    end
    assert_select "li.list-group-item a[href=?]", "/usage/npm/%23ansi-styles"
    assert_select "li.list-group-item:last-child span:first-child", text: "7"

    get api_v1_ecosystem_usage_url("npm"), params: filters
    assert_response :success
    assert_equal names.excluding("invalid\nfragment"), response.parsed_body.pluck("name")
    assert_equal "/api/v1/usage/npm/%23ansi-styles", URI(response.parsed_body.first.fetch("package_usage_url")).path
    assert_includes response.headers["Link"], 'rel="next"'
  end

  test "an empty ranked API page still links to the next snapshot rank" do
    expect_counts(2)
    ["bad\nname", "valid"].each_with_index do |name, index|
      @client.expects(:query).with { |sql, args|
        sql.include?("ORDER BY popularity_rank") && args[:first] == index + 1 && args[:last] == index + 1
      }.returns([{ "package_name" => name, "dependents_count" => 1 }])
    end

    get api_v1_ecosystem_usage_url("npm"), params: { per_page: 1 }
    assert_response :success
    assert_equal [], response.parsed_body
    assert_equal ["10001", "10001"], response.headers.values_at("Total-Count", "Total-Pages")
    get response.headers.fetch("Link")[/<([^>]+)>; rel="next"/, 1]
    assert_response :success
    assert_equal "valid", response.parsed_body.sole.fetch("name")
  end

  test "a snapshot package links to visible HTML dependents without a usage record" do
    repo = create(:repository, private: false)
    expect_counts(1)
    @client.expects(:query).with { |sql, _| sql.include?("ORDER BY popularity_rank") }
      .returns([{ "package_name" => "example", "dependents_count" => 1 }])
    get ecosystem_usage_url("npm"), params: { per_page: 1 }
    assert_response :success
    @client.expects(:query).with { |_, args| args[:package] == "example" }.returns([{ "id" => repo.id }])
    get css_select("li.list-group-item a").first["href"]
    assert_response :success
    assert_select "#repository_#{repo.id}"
    assert_not PackageUsage.exists?(name: "example")
  end

  test "an out-of-range page and an unknown ecosystem have no packages" do
    expect_counts(2)
    get api_v1_ecosystem_usage_url("npm"), params: { page: 102 }
    assert_response :success
    assert_equal [], response.parsed_body
    get api_v1_ecosystem_usage_url("unknown")
    assert_response :success
    assert_equal [], response.parsed_body
  end

  test "invalid options and unavailable rankings never return the stale list" do
    invalid = [{ sort: ["bad"] }, { per_page: ["2"] }]
    [0, -1, "abc"].each { |value| invalid.push({ page: value }, { per_page: value }) }
    invalid.each do |filters|
      get api_v1_ecosystem_usage_url("npm"), params: filters
      assert_response :bad_request
    end
    @client.expects(:query).twice.returns([]).then.raises(Faraday::TimeoutError)
    [usage_index_url, api_v1_ecosystem_usage_url("npm")].each do |url|
      get url
      assert_response :service_unavailable
      assert_includes response.headers["Cache-Control"], "no-store"
      assert_nil response.headers["CDN-Cache-Control"]
    end
  end

  test "unknown API sorts use popularity while HTML rejects invalid options" do
    expect_counts(1)
    @client.expects(:query).with { |sql, _| sql.include?("ORDER BY popularity_rank") }
      .returns([{ "package_name" => "debug", "dependents_count" => 12 }])
    get api_v1_ecosystem_usage_url("npm"), params: { sort: "dependents_count", per_page: 1 }
    assert_response :success
    assert_equal "debug", response.parsed_body.sole["name"]

    get ecosystem_usage_url("npm"), params: { sort: "bad" }
    assert_response :bad_request
    assert_equal "text/plain", response.media_type
  end

  test "a ranked package with only hidden repositories has an empty HTML list" do
    hidden = create(:repository, private: true)
    @client.expects(:query).returns([{ "id" => hidden.id }])
    @client.expects(:query).with { |sql, _| sql.include?("count() AS total") }.returns([{ "total" => 1 }])
    get usage_url("npm", "example")
    assert_response :success
    assert_includes response.body, "No visible repositories on this page."
    assert_not_includes response.body, hidden.full_name

    @client.expects(:query).twice.returns([]).then.returns([{ "total" => 0 }])
    get usage_url("npm", "absent")
    assert_response :not_found
  end

  test "only the API ecosystem list lifts the page cap" do
    [api_v1_usage_index_url, api_v1_usage_url("npm", "example")].each do |url|
      get url, params: { page: 101 }
      assert_response :bad_request
    end
    get api_v1_usage_url("NPM", "example")
    assert_response :not_found
  end

  test "HTML ecosystem and API package failures are uncached" do
    @client.expects(:query).twice.raises(Faraday::TimeoutError)
    get ecosystem_usage_url("npm")
    assert_response :service_unavailable
    assert_equal "text/plain", response.media_type
    assert_includes response.headers["Cache-Control"], "no-store"
    get api_v1_usage_url("npm", "example")
    assert_response :service_unavailable
    assert_includes response.headers["Cache-Control"], "no-store"
  end

  test "a stale usage alone cannot make a package appear in the snapshot" do
    @client.expects(:query).returns([{ "total" => 0 }])
    get api_v1_usage_url("npm", "stale")
    assert_response :not_found
  end
end
