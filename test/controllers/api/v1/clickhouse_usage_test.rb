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

  def setup_clickhouse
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
    client
  end

  def setup_declarations
    setup_clickhouse
    ENV["CLICKHOUSE_DEPENDENT_REPOSITORIES"] = "*"
    table = "#{@database}.dependent_repositories"
    @admin.post("", "TRUNCATE TABLE #{table}")
    @admin.post("", <<~SQL)
      ALTER TABLE #{table} ADD COLUMN language String DEFAULT 'Ruby', ADD COLUMN dependency_flags UInt16,
        ADD COLUMN declarations Array(Tuple(requirements Nullable(String),
          manifest_kind LowCardinality(Nullable(String)), kind LowCardinality(Nullable(String))))
    SQL
    @admin.post("", <<~SQL)
      INSERT INTO #{table} (id, ecosystem, package_name, dependency_flags, declarations) VALUES
        (#{@repos[0].id}, 'pypi', 'torch', 36, [('>=1,<2','manifest','runtime'),
          ('>=1,<2','manifest','runtime'), ('1.5','lockfile','development')]),
        (#{@repos[1].id}, 'pypi', 'torch', 4, [('1.5','manifest','runtime'), ('','manifest','runtime')]),
        (#{@repos[2].id}, 'pypi', 'torch', 4, [('2.0','manifest','runtime'), (NULL,'manifest','runtime')])
    SQL
    @requirements_url = api_v1_usage_requirements_url("pypi", "torch")
  end
  test "usage sidebar suggestions and exact matches work with only HTML ClickHouse enabled" do
    previous_html = ENV["CLICKHOUSE_HTML_USAGE"]
    setup_declarations
    ENV.delete("CLICKHOUSE_DEPENDENT_REPOSITORIES")
    ENV["CLICKHOUSE_HTML_USAGE"] = "pypi"
    url = usage_url("pypi", "torch")
    get url, params: { requirement: " " }
    assert_response :success
    assert_select ".repository", count: 3

    get css_select("aside input[name=requirement]").sole["data-requirements-url"]
    assert_response :success
    assert_equal ["1.5", 2], response.parsed_body.first.values_at("requirement", "dependents_count")

    get url, params: { requirement: "1.5" }
    assert_response :success
    assert_select ".repository", count: 2

    get url, params: { requirement: "1.5 " }
    assert_response :success
    assert_select ".repository", count: 0
  ensure
    ENV["CLICKHOUSE_HTML_USAGE"] = previous_html
  end


  test "popular requirements count each repository once and cache by snapshot and declaration filters" do
    setup_declarations
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    get @requirements_url
    assert_response :success
    assert_equal "max-age=300, must-revalidate", response.headers["CDN-Cache-Control"]
    assert_equal [["1.5", 2], ["2.0", 1], [">=1,<2", 1]], response.parsed_body.pluck("requirement", "dependents_count")
    get @requirements_url, params: { kind: "development", file_kind: "lockfile" }
    assert_equal [["1.5", 1]], response.parsed_body.pluck("requirement", "dependents_count")
    get @requirements_url, params: { kind: "runtime", file_kind: "lockfile" }
    assert_equal [], response.parsed_body

    table = "#{@database}.dependent_repositories"
    @admin.post("", "TRUNCATE TABLE #{table}")
    get @requirements_url
    assert_equal 3, response.parsed_body.size
    @admin.post("", "RENAME TABLE #{table} TO #{@database}.previous")
    @admin.post("", "CREATE TABLE #{table} AS #{@database}.previous ENGINE = Memory")
    get @requirements_url
    assert_equal [], response.parsed_body
  end

  test "successful empty summaries are cached" do
    setup_declarations
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    filters = { kind: "runtime", file_kind: "lockfile" }
    get @requirements_url, params: filters
    assert_equal [], response.parsed_body
    @admin.post("", <<~SQL)
      INSERT INTO #{@database}.dependent_repositories (id, ecosystem, package_name, dependency_flags, declarations)
      VALUES (#{@repos.first.id}, 'pypi', 'torch', 64, [('new', 'lockfile', 'runtime')])
    SQL
    get @requirements_url, params: filters
    assert_equal [], response.parsed_body
  end

  test "cached requirement text needs a visible contributor" do
    setup_declarations
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    get @requirements_url
    assert_equal 3, response.parsed_body.size
    create(:owner, host: @repos.first.host, login: "ORG", hidden: true)
    Repository.stubs(:blocked_topics).returns(["blocked"])
    @repos.last.update_column(:topics, ["blocked"])
    get @requirements_url
    assert_equal [{ "requirement" => "1.5", "dependents_count" => 2 }], response.parsed_body
    get @requirements_url, params: { kind: "development" }
    assert_equal [], response.parsed_body
  end

  test "a visible contributor outside the cached sample keeps the requirement visible" do
    setup_declarations
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    ids = create_list(:repository, 8, private: true).map(&:id) << @repos.last.id
    @admin.post("", <<~SQL)
      INSERT INTO #{@database}.dependent_repositories (id, ecosystem, package_name, dependency_flags, declarations)
      SELECT arrayJoin([#{ids.first(8).join(",")}]), 'pypi', 'torch', 4, [('2.0', 'manifest', 'runtime')]
    SQL

    # Each of nine contributors takes a turn as the only visible one in a fixed sample of eight.
    ids.each do |id|
      Repository.where(id: ids).update_all(private: true)
      Repository.where(id: id).update_all(private: false)
      get @requirements_url, params: { kind: "runtime" }
      assert_equal ["2.0", 9], response.parsed_body.first.values_at("requirement", "dependents_count")
    end
    Repository.where(id: ids).update_all(private: true)
    get @requirements_url, params: { kind: "runtime" }
    refute_includes response.parsed_body.pluck("requirement"), "2.0"
  end

  test "a failed summary is retried on the next request" do
    setup_declarations
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    table = "#{@database}.dependent_repositories"
    @admin.post("", "ALTER TABLE #{table} RENAME COLUMN declarations TO unavailable")
    get @requirements_url
    assert_response :service_unavailable
    assert_includes response.headers["Cache-Control"], "no-store"
    @admin.post("", "ALTER TABLE #{table} RENAME COLUMN unavailable TO declarations")
    get @requirements_url
    assert_response :success
    assert_equal 3, response.parsed_body.size
  end

  test "exact filters preserve backslashes, tabs and Unicode at the twenty value limit" do
    setup_declarations
    requirement = "file:..\\café\t1"
    @admin.post("", <<~SQL)
      INSERT INTO #{@database}.dependent_repositories (id, ecosystem, package_name, dependency_flags, declarations)
      SELECT #{@repos.first.id}, 'npm', 'escaped', 4, [(unhex('#{requirement.unpack1("H*")}'), 'manifest', 'runtime')]
    SQL
    values = Array.new(18, "other") + [requirement, requirement]
    get api_v1_usage_dependent_repositories_url("npm", "escaped"), params: { requirements: values }
    assert_response :success
    assert_equal [@repos.first.id], response.parsed_body.pluck("id")
  end

  test "requirement filters combine with repository filters and sorting" do
    setup_declarations
    get @url, params: { requirements: ["1.5", "2.0"], language: "ruby", fork: "false", sort: "id", order: "desc" }
    assert_equal @repos.map(&:id).sort.reverse, response.parsed_body.pluck("id")
    get @url, params: { requirements: ["1.5"], fork: "true" }
    assert_equal [], response.parsed_body
  end

  test "a failed existence count cannot turn an empty filtered page into success" do
    client = mock
    ClickhouseClient.stubs(:from_env).returns(client)
    client.expects(:query).with { |sql, _| sql.include?("SELECT id") }.returns([])
    client.expects(:query).with { |sql, _| sql.include?("count()") }.raises(ClickhouseClient::Error)
    get @url, params: { clickhouse: "true", requirements: ["missing"] }
    assert_response :service_unavailable
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_nil response.headers["CDN-Cache-Control"]
  end

  test "scoped packages return the top twenty requirements without shadowing package paths" do
    setup_declarations
    @admin.post("", <<~SQL)
      INSERT INTO #{@database}.dependent_repositories (id, ecosystem, package_name, declarations)
      SELECT #{@repos.first.id}, 'npm', '@scope/ui', arrayMap(n -> (toString(n), 'manifest', 'runtime'), range(25))
    SQL
    get api_v1_usage_requirements_url("npm", "@scope/ui")
    assert_response :success
    assert_equal (0...25).map(&:to_s).sort.first(20), response.parsed_body.pluck("requirement")
    get api_v1_usage_requirements_url("npm", "@scope/ui"), params: { kind: "invalid" }
    assert_response :bad_request
    get api_v1_usage_requirements_url("npm", "@scope/ui"), params: { clickhouse: "false" }
    assert_response :bad_request
  end

  test "requirement lists keep ranges intact and match kind and file on the same declaration" do
    setup_declarations
    filters = { requirements: ["1.5", "2.0"], kind: "runtime", file_kind: "manifest", per_page: 1 }
    get @url, params: filters
    assert_response :success
    assert_equal [@repos[1].id], response.parsed_body.pluck("id")
    next_url = response.headers.fetch("Link")[/<([^>]+)>;\s*rel="?next/, 1]
    assert next_url
    get next_url
    assert_response :success
    assert_equal [@repos[2].id], response.parsed_body.pluck("id")
    get @url, params: { requirements: [">=1,<2"] }
    assert_equal [@repos.first.id], response.parsed_body.pluck("id")
    get @url, params: { requirements: ["1"] }
    assert_equal [], response.parsed_body
    get @url, params: { requirements: ["1.5", ">=1,<2"], after_id: @repos.first.id }
    assert_equal [@repos[1].id], response.parsed_body.pluck("id")
  end

  test "invalid or unavailable requirements never return an unfiltered listing" do
    setup_clickhouse
    ENV["CLICKHOUSE_DEPENDENT_REPOSITORIES"] = "*"
    ["1.0", { value: "1" }, Array.new(21, "1")].each do |value|
      get @url, params: { requirements: value }
      assert_response :bad_request
    end
    get @url, params: { requirements: ["1"], clickhouse: "false" }
    assert_response :bad_request
    get @url, params: { requirements: ["1"] }
    assert_response :service_unavailable
    assert_includes response.headers["Cache-Control"], "no-store"
    get @url, params: { requirements: ["1"], host_name: "unknown.example" }
    assert_response :service_unavailable
    get api_v1_usage_requirements_url("pypi", "torch")
    assert_response :service_unavailable
    assert_includes response.headers["Cache-Control"], "no-store"
  end

  test "filters match the same declaration and combine with repository filters and pagination" do
    setup_clickhouse
    table = "#{@database}.dependent_repositories"
    @admin.post("", "TRUNCATE TABLE #{table}")
    @admin.post("", "ALTER TABLE #{table} ADD COLUMN host_id Int32, ADD COLUMN language String, ADD COLUMN dependency_flags UInt16")
    first, second, third = @repos
    # Runtime manifest + development lockfile, the inverse, then runtime manifest only.
    @admin.post("", <<~SQL)
      INSERT INTO #{table} (id, ecosystem, package_name, host_id, language, dependency_flags, stargazers_count) VALUES
        (#{first.id}, 'pypi', 'torch', #{first.host_id}, 'Ruby', 36, 10),
        (#{second.id}, 'pypi', 'torch', #{second.host_id}, 'Ruby', 66, 10),
        (#{third.id}, 'pypi', 'torch', #{third.host_id}, 'Python', 4, 10)
    SQL
    ENV["CLICKHOUSE_DEPENDENT_REPOSITORIES"] = "*"
    get @url
    cache = response.headers.values_at("Cache-Control", "CDN-Cache-Control")
    filters = { kind: "runtime", file_kind: "manifest", per_page: 1 }
    get @url, params: filters
    assert_response :success
    assert_equal cache, response.headers.values_at("Cache-Control", "CDN-Cache-Control")
    assert_equal [first.id], response.parsed_body.pluck("id")
    assert_includes response.headers.fetch("Link"), "kind=runtime"
    get @url, params: filters.merge(page: 2)
    assert_equal [third.id], response.parsed_body.pluck("id")
    get @url, params: filters.merge(language: "rUBY", after_id: first.id)
    assert_equal [], response.parsed_body
    get @url, params: { host_name: second.host.name.upcase, language: "ruby", kind: "development", file_kind: "manifest" }
    assert_equal [second.id], response.parsed_body.pluck("id")
    get @url, params: { host_name: URI(first.host.url).host }
    assert_equal [first.id], response.parsed_body.pluck("id")
    get @url, params: { host_name: first.host.name, file_kind: "lockfile", kind: "runtime" }
    assert_equal [], response.parsed_body
    get @url, params: { host_name: "unknown.example" }
    assert_equal [], response.parsed_body
    get api_v1_usage_dependent_repositories_url("pypi", "missing"), params: { host_name: "unknown.example" }
    assert_response :not_found
  end

  test "invalid filters never fall back to unfiltered PostgreSQL results" do
    ClickhouseClient.stubs(:from_env).returns(mock)
    [{ kind: "other" }, { file_kind: "unknown" }, { language: ["Ruby"] }, { host_name: [] },
     { kind: "runtime", min_stars: "bad" }, { language: "Ruby", clickhouse: "false" }].each do |filters|
      get @url, params: { clickhouse: "true" }.merge(filters)
      assert_response :bad_request
      assert_includes response.headers["Cache-Control"], "no-store"
      assert_nil response.headers["CDN-Cache-Control"]
    end
  end

  test "blank filters preserve the existing listing on either source" do
    setup_clickhouse
    %w[true false].each do |override|
      get @url, params: { clickhouse: override, language: " ", host_name: "", kind: "", file_kind: "" }
      assert_response :success
      assert_equal override == "true" ? "clickhouse" : "postgres", response.headers["X-Source"]
      assert_equal @repos.map(&:id), response.parsed_body.pluck("id")
    end
  end

  test "out-of-range numeric filters cannot wrap or fall back to PostgreSQL" do
    setup_clickhouse
    %i[min_stars after_id].each do |key|
      [-(2**63), 2**63 - 1].each do |limit|
        get @url, params: { clickhouse: "true", key => limit }
        assert_response :success
        assert_equal limit.negative? ? @repos.map(&:id) : [], response.parsed_body.pluck("id")
      end
      [-(2**63) - 1, 2**63].each do |overflow|
        get @url, params: { clickhouse: "true", key => overflow }
        assert_response :bad_request
        get @url, params: { clickhouse: "true", kind: "runtime", key => overflow }
        assert_response :bad_request
        assert_includes response.headers["Cache-Control"], "no-store"
      end
    end
  end

  test "filters outside the rollout return a client error without querying ClickHouse" do
    ENV["CLICKHOUSE_DEPENDENT_REPOSITORIES"] = "npm"
    ClickhouseClient.expects(:from_env).never
    get @url, params: { language: "Ruby" }
    assert_response :bad_request
    assert_includes response.headers["Cache-Control"], "no-store"
  end

  test "unavailable filters return an uncached error even if PostgreSQL has dependents" do
    client = mock
    client.stubs(:query).raises(Faraday::TimeoutError)
    ClickhouseClient.stubs(:from_env).returns(client)
    get @url, params: { clickhouse: "true", kind: "runtime" }
    assert_response :service_unavailable
    assert response.parsed_body.key?("error")
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_nil response.headers["CDN-Cache-Control"]
  end

  test "a visible ClickHouse page needs no usage or dependency lookup for an unseen package" do
    setup_clickhouse
    @usage.destroy!
    create(:dependency, ecosystem: "pypi", package_name: "torch")
    PackageUsage.any_instance.expects(:sync).never

    assert_no_queries_match(/FROM "(package_usages|dependencies)"/) do
      get @url, params: { clickhouse: "true" }
    end
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal @repos.map(&:id), response.parsed_body.pluck("id")
    assert_empty PackageUsage.all
  end

  test "empty ClickHouse pages distinguish known dependencies from missing packages without syncing" do
    setup_clickhouse
    @usage.destroy!
    create(:dependency, ecosystem: "pypi", package_name: "torch")
    PackageUsage.any_instance.expects(:sync).never
    ENV["CLICKHOUSE_DEPENDENT_REPOSITORIES"] = "pypi"

    get @url, params: { min_stars: 11 }
    assert_response :success
    assert_equal [], response.parsed_body
    assert_empty PackageUsage.all
    get api_v1_usage_dependent_repositories_url("pypi", "missing")
    assert_response :not_found
  end

  test "matches the PostgreSQL JSON and pagination with a filtered ClickHouse page" do
    setup_clickhouse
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
    assert_equal [@repos.third.id, @repos.first.id], response.parsed_body.pluck("id")
    assert_not_includes response.headers["Link"].to_s, "next"
    get @url, params: filters.merge(per_page: 1, page: 2)
    assert_equal [@repos.first.id], response.parsed_body.pluck("id")
    assert_not_includes response.headers["Link"].to_s, "next"
    get @url, params: filters.merge(min_stars: "011")
    assert_equal [], response.parsed_body
  end

  test "both sources derive missing owners and still respect hidden owners" do
    setup_clickhouse
    @repos.first.update_column(:owner, nil)
    @repos.second.update_column(:owner, nil)
    create(:owner, host: @repos.second.host, login: "ORG", hidden: true)

    %w[true false].each do |override|
      get @url, params: { clickhouse: override }
      assert_response :success
      assert_equal [@repos.first.id, @repos.third.id], response.parsed_body.pluck("id")
      assert_equal "org", response.parsed_body.first.fetch("owner")
    end
  end

  test "publishing between lookups cannot mix dependent repository snapshots" do
    client = setup_clickhouse
    table = "#{@database}.dependent_repositories"
    @admin.post("", "CREATE TABLE #{@database}.replacement AS #{table}")
    @admin.post("", "INSERT INTO #{@database}.replacement SELECT * FROM #{table} WHERE id != #{@repos.first.id}")
    @admin.post("", "TRUNCATE TABLE #{table}")
    @admin.post("", "INSERT INTO #{table} VALUES (#{@repos.first.id}, 'pypi', 'torch', 0, false, false, 10)")
    @admin.post("", "INSERT INTO #{table} SELECT number + 1000000, 'pypi', 'torch', 0, false, false, 0 FROM numbers(63)")
    admin = @admin
    exchange = "EXCHANGE TABLES #{table} AND #{@database}.replacement"
    client.define_singleton_method(:query) do |*args|
      super(*args).tap do
        admin.post("", exchange) if exchange
        exchange = nil
      end
    end

    get @url, params: { per_page: 2, clickhouse: "true" }
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal @repos.last(2).map(&:id), response.parsed_body.pluck("id")
  end

  test "a full page still has a next link at the maximum page size" do
    setup_clickhouse
    host_id = @repos.first.host_id
    rows = 998.times.map do |i|
      { host_id: host_id, full_name: "org/project#{i}", owner: "org", private: false,
        created_at: Time.current, updated_at: Time.current }
    end
    ids = Repository.insert_all!(rows, returning: [:id]).rows.flatten.sort
    values = ids.map { |id| "(#{id}, 'pypi', 'torch', 0, false, false, 0)" }.join(",")
    @admin.post("", "INSERT INTO #{@database}.dependent_repositories VALUES #{values}")

    get @url, params: { per_page: 1000, clickhouse: "true" }
    assert_equal 1000, response.parsed_body.size
    assert_includes response.headers["Link"], "next"
    get @url, params: { per_page: 1000, page: 2, clickhouse: "true" }
    assert_equal [ids.last], response.parsed_body.pluck("id")
  end

  test "both paths exclude hidden owners, private, removed and blocked repositories before pagination" do
    create(:owner, host: @repos.first.host, login: "ORG", hidden: true)
    @repos.second.update_column(:private, true)
    @repos.third.update_column(:status, "Removed")
    blocked = create(:repository, private: false, topics: ["blocked"])
    visible = create(:repository, private: false)
    @usage.repositories << [blocked, visible]
    Repository.stubs(:blocked_topics).returns(["blocked"])
    ids = (1000000..1000063).to_a + (@repos + [blocked, visible]).map(&:id)
    client = Object.new
    client.define_singleton_method(:query) do |_sql, params|
      ids.drop(params.fetch(:offset)).take(params.fetch(:size)).map { |id| { "id" => id } }
    end
    ClickhouseClient.stubs(:from_env).returns(client)
    %w[true false].each do |override|
      get @url, params: { clickhouse: override, per_page: 1 }
      assert_response :success
      assert_equal [visible.id], response.parsed_body.pluck("id")
      assert_not_includes response.headers["Link"].to_s, "next"
    end
  end

  test "a differently cased ecosystem still requires an exact usage or dependency" do
    ClickhouseClient.expects(:from_env).never
    get api_v1_usage_requirements_url("PyPI", "torch"), params: { clickhouse: "true" }
    assert_response :not_found
    get api_v1_usage_dependent_repositories_url("PyPI", "torch"), params: { clickhouse: "true" }
    assert_response :not_found
    get api_v1_usage_dependent_repositories_url("PyPI", "torch"), params: { clickhouse: "true", kind: "runtime" }
    assert_response :not_found
  end

  test "unsupported sorts keep ClickHouse membership and default to ascending id" do
    setup_clickhouse
    @usage.repositories.delete(@repos.last)

    %w[last_synced_at invalid].each do |field|
      get @url, params: { clickhouse: "true", sort: field, order: "desc" }
      assert_response :success
      assert_equal "clickhouse", response.headers["X-Source"]
      assert_equal @repos.map(&:id), response.parsed_body.pluck("id")
    end
  end

  test "mixed sorts preserve valid fields and their matching directions on both sources" do
    setup_clickhouse
    %w[true false].each do |override|
      get @url, params: { clickhouse: override, sort: "last_synced_at,id,full_name,size", order: "asc,bad,desc" }
      assert_response :success
      assert_equal (override == "true" ? "clickhouse" : "postgres"), response.headers["X-Source"]
      assert_equal %w[org/z org/b org/a], response.parsed_body.pluck("full_name")
    end
  end

  test "unexpected argument errors propagate" do
    ClickhouseClient.stubs(:from_env).raises(ArgumentError, "unexpected client error")
    get @url, params: { clickhouse: "true" }
    assert_response :internal_server_error
  end

  test "a timeout retries the same filtered read and keeps ClickHouse-only results" do
    @usage.repositories.delete(@repos.last)
    client = mock
    ClickhouseClient.stubs(:from_env).returns(client)
    client.expects(:query).twice.with { |sql, filters|
      sql.include?("ORDER BY stargazers_count DESC") && filters[:stars] == 5 && filters[:package] == "torch"
    }.raises(Faraday::TimeoutError).then.returns([{ "id" => @repos.last.id }])

    get @url, params: { clickhouse: "true", min_stars: 5, sort: "stargazers_count", order: "desc" }
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal [@repos.last.id], response.parsed_body.pluck("id")
  end

  test "a second timeout falls back to PostgreSQL without caching" do
    ENV["CLICKHOUSE_DEPENDENT_REPOSITORIES"] = "*"
    client = mock
    ClickhouseClient.stubs(:from_env).returns(client)
    client.expects(:query).twice.raises(Faraday::TimeoutError)

    get @url
    assert_response :success
    assert_equal "postgres", response.headers["X-Source"]
    assert_equal @repos.map(&:id), response.parsed_body.pluck("id")
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_nil response.headers["CDN-Cache-Control"]
  end

  test "a larger read after filtering hidden repositories cannot retry again" do
    client = mock
    ClickhouseClient.stubs(:from_env).returns(client)
    missing = (1000000..1000063).map { |id| { "id" => id } }
    client.expects(:query).times(3).raises(Faraday::TimeoutError).then.returns(missing).then.raises(Faraday::TimeoutError)

    get @url, params: { clickhouse: "true", per_page: 1 }
    assert_response :success
    assert_equal "postgres", response.headers["X-Source"]
    assert_equal [@repos.first.id], response.parsed_body.pluck("id")
  end

  test "a timeout after the retry window falls straight back to PostgreSQL" do
    stub_const(ClickhouseDependentRepositories, :RETRY_WINDOW, 0.seconds) do
      client = mock
      ClickhouseClient.stubs(:from_env).returns(client)
      client.expects(:query).never
      get @url, params: { clickhouse: "true" }
      assert_response :success
      assert_equal "postgres", response.headers["X-Source"]
    end
  end

  test "a slow retry is cut short before falling back" do
    calls = 0
    client = Object.new
    client.define_singleton_method(:query) do |_sql, _params|
      calls += 1
      raise Faraday::TimeoutError if calls == 1
      sleep 1
      []
    end
    ClickhouseClient.stubs(:from_env).returns(client)
    stub_const(ClickhouseDependentRepositories, :RETRY_TIMEOUT, 0.05) do
      get @url, params: { clickhouse: "true" }
    end
    assert_response :success
    assert_equal 2, calls
    assert_equal "postgres", response.headers["X-Source"]
    assert_equal @repos.map(&:id), response.parsed_body.pluck("id")
  end

  test "a slow visibility refill after a successful retry still has a deadline" do
    calls = 0
    client = Object.new
    client.define_singleton_method(:query) do |_sql, _params|
      calls += 1
      case calls
      when 1 then raise Faraday::TimeoutError
      when 2 then (1000000..1000063).map { |id| { "id" => id } }
      else
        sleep 1
        []
      end
    end
    ClickhouseClient.stubs(:from_env).returns(client)
    stub_const(ClickhouseDependentRepositories, :RETRY_WINDOW, 0.25.seconds) do
      get @url, params: { clickhouse: "true", per_page: 1 }
    end
    assert_response :success
    assert_equal 3, calls
    assert_equal "postgres", response.headers["X-Source"]
    assert_equal [@repos.first.id], response.parsed_body.pluck("id")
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

  test "ClickHouse failure still creates and syncs a missing usage on the PostgreSQL path" do
    @usage.destroy!
    create(:dependency, ecosystem: "pypi", package_name: "torch")
    ClickhouseClient.stubs(:from_env).raises(ClickhouseClient::Error)
    PackageUsage.any_instance.expects(:sync).once

    get @url, params: { clickhouse: "true" }
    assert_response :success
    assert_equal "postgres", response.headers["X-Source"]
    assert PackageUsage.exists?(ecosystem: "pypi", name: "torch")
  end
end
