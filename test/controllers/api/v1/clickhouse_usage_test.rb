require "test_helper"

class ClickhouseUsageTest < ActionDispatch::IntegrationTest
  setup do
    @previous = ENV.delete("CLICKHOUSE_DEPENDENT_REPOSITORIES")
    @usage = create(:package_usage, ecosystem: "pypi", name: "torch")
    @repos = %w[z a b].map do |name|
      create(:repository, full_name: "org/#{name}", owner: "org", private: false, stargazers_count: 10)
    end
    @usage.repositories << @repos
    @url = api_v1_usage_dependent_repositories_url("pypi", "torch")
  end

  teardown do
    ENV["CLICKHOUSE_DEPENDENT_REPOSITORIES"] = @previous
    @admin&.post("", "DROP DATABASE IF EXISTS #{@database} SYNC")
    WebMock.disable_net_connect!
  end

  test "matches the PostgreSQL JSON and pagination with a filtered ClickHouse page" do
    url = ENV["CLICKHOUSE_TEST_URL"] || skip("set CLICKHOUSE_TEST_URL")
    WebMock.disable_net_connect!(allow: url)
    @admin = Faraday.new(url: url) { |http| http.response :raise_error }
    @database = "usage_#{SecureRandom.hex(8)}"
    @admin.post("", "CREATE DATABASE #{@database}")
    @admin.post("", <<~SQL)
      CREATE TABLE #{@database}.dependent_repositories
        (id Int64, ecosystem String, package_name String, name_rank UInt64,
         fork Bool, archived Bool, stargazers_count Int32) ENGINE = Memory
    SQL
    @repos.zip([3, 1, 2]).each do |repo, rank|
      @admin.post("", "INSERT INTO #{@database}.dependent_repositories VALUES (#{repo.id}, 'pypi', 'torch', #{rank}, false, false, 10)")
    end
    client = ClickhouseClient.new(url: url, database: @database, user: "default", password: "")
    ClickhouseClient.stubs(:from_env).returns(client)
    filters = { sort: "full_name", order: "asc", per_page: 2, fork: "false", archived: "false",
                starred: "true", min_stars: 5, after_id: @repos.first.id - 1 }
    get @url, params: filters
    assert_response :success
    json = response.body
    links = response.headers.fetch("Link")
    assert_includes links, "next"

    ENV["CLICKHOUSE_DEPENDENT_REPOSITORIES"] = "npm, PyPI"
    get @url, params: filters
    assert_response :success
    assert_equal json, response.body
    assert_equal links, response.headers["Link"]
    get @url, params: filters.merge(page: 2, clickhouse: "true")
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal [@repos.first.id], response.parsed_body.pluck("id")
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_nil response.headers["CDN-Cache-Control"]

    @repos.second.update_column(:private, true)
    get @url, params: filters
    assert_equal [@repos.third.id], response.parsed_body.pluck("id")
    get @url, params: filters.merge(min_stars: "011")
    assert_equal [], response.parsed_body

    @admin.post("", "INSERT INTO #{@database}.dependent_repositories SELECT number + 10000000000, 'pypi', 'large', number, false, false, 10 FROM numbers(1001)")
    lookup = ClickhouseDependentRepositories.new("pypi", "large", client: client)
    assert_equal 1001, lookup.ids(per_page: 1000, lookahead: true).size
    assert_equal [10000001000], lookup.ids(per_page: 1000, page: 2, lookahead: true)
  end

  test "override uses PostgreSQL and failure falls back without caching" do
    ENV["CLICKHOUSE_DEPENDENT_REPOSITORIES"] = "*"
    ClickhouseClient.expects(:from_env).once.raises(ClickhouseClient::Error)
    get @url, params: { clickhouse: "false" }
    assert_equal "postgres", response.headers["X-Source"]
    assert_includes response.headers["Cache-Control"], "no-store"
    get @url
    assert_response :success
    assert_equal @repos.map(&:id), response.parsed_body.pluck("id")
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_nil response.headers["CDN-Cache-Control"]
  end
end
