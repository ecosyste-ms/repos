require "test_helper"

class ClickhouseDependentRepositoriesTest < ActiveSupport::TestCase
  STAGES = %w[1_clones 2_edges 3_memberships 4_publish].to_h do |stage|
    [stage, Rails.root.join("lib/clickhouse/rebuild_dependents", "#{stage}.sql").read]
  end
  REVISION = Digest::SHA256.hexdigest(STAGES.values.join)

  setup do
    skip "set CLICKHOUSE_TEST_URL to run the integration test" unless ENV["CLICKHOUSE_TEST_URL"]
    url = ENV.fetch("CLICKHOUSE_TEST_URL")
    WebMock.disable_net_connect!(allow: url)
    @admin = Faraday.new(url: url) { |http| http.response :raise_error }
    @session = SecureRandom.hex(8)
    @mirror, @scratch, @serving = %w[mirror scratch serving].map { |name| "#{name}_#{@session}" }
    [@mirror, @scratch, @serving].each { |database| execute("CREATE DATABASE #{database}") }
    @client = ClickhouseClient.new(url: url, database: @serving, user: "default", password: "")
    execute("USE #{@mirror}")
    execute(<<~SQL)
      CREATE TABLE repositories (
        id Int64, host_id Nullable(Int32) DEFAULT 1, full_name Nullable(String),
        private Nullable(Bool) DEFAULT false, status Nullable(String),
        updated_at DateTime64(6), created_at DateTime64(6), last_synced_at Nullable(DateTime64(6)),
        stargazers_count Nullable(Int32), forks_count Nullable(Int32), open_issues_count Nullable(Int32),
        subscribers_count Nullable(Int32), size Nullable(Int32), pushed_at Nullable(DateTime64(6)),
        language Nullable(String), tags_count Nullable(Int32), fork Nullable(Bool), archived Nullable(Bool),
        _peerdb_is_deleted UInt8, _peerdb_version UInt64
      ) ENGINE = ReplacingMergeTree(_peerdb_version) ORDER BY id;
      CREATE TABLE manifests (
        id Int64, repository_id Nullable(Int32), tag_id Nullable(Int32), kind Nullable(String), filepath Nullable(String),
        _peerdb_is_deleted UInt8, _peerdb_version UInt64
      ) ENGINE = ReplacingMergeTree(_peerdb_version) ORDER BY id;
      CREATE TABLE dependencies (
        id Int64, manifest_id Nullable(Int32), repository_id Nullable(Int32), ecosystem Nullable(String),
        package_name Nullable(String), direct Nullable(Bool), kind Nullable(String), requirements Nullable(String),
        _peerdb_is_deleted UInt8, _peerdb_version UInt64
      ) ENGINE = ReplacingMergeTree(_peerdb_version) ORDER BY id
    SQL
    execute(<<~SQL)
      INSERT INTO repositories (id, full_name, stargazers_count, fork, archived, private, status) VALUES
      (1, 'org/z', NULL, false, false, false, NULL), (2, 'org/a', 10, true, false, false, NULL),
      (3, 'org/a', 0, false, true, false, NULL), (4, 'org/private', 5, false, false, true, NULL),
      (5, 'org/gone', 15, false, false, false, 'Removed')
    SQL
    execute(<<~SQL)
      INSERT INTO manifests (id, repository_id, tag_id) VALUES
      (11, 1, NULL), (12, 1, NULL), (13, 2, NULL), (14, 3, NULL), (15, 3, 77),
      (16, 4, NULL), (17, 5, NULL), (18, 999, NULL), (19, NULL, 1)
    SQL
    execute(<<~SQL)
      INSERT INTO dependencies (id, manifest_id, repository_id, ecosystem, package_name, direct) VALUES
      (25000000001, 11, 1, 'PyPI', 'torch', true), (2, 12, 1, 'pypi', 'torch', false),
      (3, 13, 77, 'pypi', 'torch', false), (4, 14, NULL, 'pypi', 'torch', true),
      (5, 15, 3, 'pypi', 'tag-only', false), (6, 16, 4, 'pypi', 'torch', false),
      (7, 17, 5, 'pypi', 'torch', false), (8, 18, 999, 'pypi', 'torch', false),
      (9, 19, 1, 'pypi', 'tag-only', false), (10, 99, 1, 'pypi', 'orphan', true),
      (11, 13, 2, 'pypi', 'Torch', true), (12, 11, 1, 'npm', 'torch', false)
    SQL
  end

  teardown do
    if @admin
      [@mirror, @scratch, @serving].each { |database| @admin.post("", "DROP DATABASE IF EXISTS #{database} SYNC") }
    end
  ensure
    WebMock.disable_net_connect!
  end

  def execute(statements, revision: REVISION, serving: @serving)
    statements.split(";").each do |sql|
      next if sql.blank?

      @admin.post do |request|
        request.params.update(session_id: @session, param_scratch: @scratch, param_serving: serving, param_revision: revision)
        request.body = sql
      end
    end
  end

  def run_stage(name, **params)
    @session = SecureRandom.hex(8)
    execute("USE #{@mirror}")
    execute(STAGES.fetch(name), **params)
  end

  def rebuild
    STAGES.each_key { |name| run_stage(name) }
  end

  test "published rankings deduplicate repositories and retain both orderings across rebuilds" do
    execute("INSERT INTO #{@mirror}.dependencies (id, manifest_id, ecosystem, package_name) VALUES (77, 11, 'pypi', 'apple')")
    rebuild
    ranks = UsageRankings.new(client: @client)
    assert_equal({ "pypi" => 3, "npm" => 1 }, ranks.counts)
    page = Pagy.new(count: 3, page: 1, limit: 3)
    assert_equal [["torch", 3], ["Torch", 1], ["apple", 1]],
      ranks.packages("pypi", page, "dependents").map { |pkg| [pkg.name, pkg.dependents_count] }
    assert_equal %w[apple Torch torch], ranks.packages("pypi", page, "name").map(&:name)

    execute("INSERT INTO #{@mirror}.dependencies (id, manifest_id, ecosystem, package_name) VALUES (78, 11, 'npm', 'another')")
    rebuild
    assert_equal 2, UsageRankings.new(client: @client).counts["npm"]
    assert_raises(ClickhouseClient::Error) { ranks.packages("pypi", page, "name") }
    execute("EXCHANGE TABLES #{@serving}.dependent_repositories AND #{@serving}.dependent_repositories_previous")
    assert_raises(ClickhouseClient::Error) { UsageRankings.new(client: @client) }
    execute("EXCHANGE TABLES #{@serving}.usage_rankings AND #{@serving}.usage_rankings_previous")
    assert_equal ranks.counts, UsageRankings.new(client: @client).counts
  end

  test "resuming uses the original edges and cleans up interrupted work" do
    run_stage("1_clones")
    execute("CREATE TABLE #{@scratch}.edges_building (id Int64) ENGINE=Memory")
    run_stage("2_edges")
    execute("TRUNCATE TABLE #{@mirror}.dependencies")
    execute("CREATE TABLE #{@scratch}.memberships_building (id Int64) ENGINE=Memory")
    run_stage("3_memberships")
    execute("CREATE TABLE #{@scratch}.edges (id Int64) ENGINE=Memory")
    run_stage("4_publish")
    assert_equal [1, 2, 3], dependents.ids
    assert_empty @client.query("SELECT name FROM system.tables WHERE database = '#{@scratch}'")
  end

  test "rejects a changed revision, serving database or clone before resuming" do
    run_stage("1_clones")
    assert_build_mismatch("2_edges", revision: "different")
    assert_build_mismatch("2_edges", serving: @mirror)
    run_stage("2_edges")
    execute("DROP TABLE #{@scratch}.manifests; CREATE TABLE #{@scratch}.manifests CLONE AS #{@mirror}.manifests")
    assert_build_mismatch("3_memberships")
  end

  test "refuses to discard the old generation after an interrupted exchange" do
    rebuild
    run_stage("1_clones")
    run_stage("2_edges")
    run_stage("3_memberships")
    execute("CREATE TABLE #{@scratch}.candidate AS #{@serving}.dependent_repositories")
    execute("EXCHANGE TABLES #{@serving}.dependent_repositories AND #{@scratch}.candidate")
    assert_build_mismatch("4_publish")
    assert_equal 0, dependents.count
    assert_not_empty @client.query("SELECT id FROM #{@scratch}.candidate LIMIT 1")
  end

  test "refuses to retry first publication after creating the placeholder" do
    run_stage("1_clones")
    run_stage("2_edges")
    run_stage("3_memberships")
    execute("CREATE TABLE #{@serving}.dependent_repositories (id Int64) ENGINE=MergeTree ORDER BY id")
    assert_build_mismatch("4_publish")
    assert_not_empty @client.query("SELECT repository_id FROM #{@scratch}.memberships LIMIT 1")
  end

  def assert_build_mismatch(stage, **params)
    error = assert_raises(Faraday::Error) { run_stage(stage, **params) }
    assert_includes error.response_body, "Scratch tables do not match this build"
  end

  def dependents(name = "torch", **filters)
    ClickhouseDependentRepositories.new("PyPI", name, client: @client, **filters)
  end

  test "rank only plausible package names without gaps or changes to direct lookups" do
    execute(<<~SQL)
      INSERT INTO dependencies (id, manifest_id, ecosystem, package_name) VALUES
      (31, 11, 'NPM', '!!END'), (32, 11, 'npm', '@types/react'), (33, 11, 'npm', '"@types/react"'),
      (34, 11, 'PyPI', '-e .'), (35, 11, 'pypi', 'zope.interface'), (36, 11, 'pypi', '-bad'),
      (37, 11, 'RubyGems', '# nokogiri'), (38, 11, 'rubygems', 'rack-test'),
      (39, 11, 'alpm', '#'), (40, 11, 'alpm', 'libc++'),
      (41, 11, 'go', '../foo'), (42, 11, 'go', 'golang.org/x/mod'),
      (43, 11, 'go', '<input>'), (44, 11, 'custom', 'foo:bar'),
      (45, 11, 'custom', 'bad\\nname'), (46, 13, 'npm', '!!END'),
      (47, 11, 'rubygems', '-rails'), (48, 11, 'rubygems', '.cat'), (49, 11, 'npm', '-'),
      (50, 11, 'npm', '@user/_package'), (51, 11, 'npm', '@_sh/strapi-plugin-ckeditor'),
      (52, 11, 'npm', '_package'), (53, 11, 'npm', '@types')
    SQL
    rebuild

    ranks = UsageRankings.new(client: @client)
    expected = {
      "npm" => %w[- @_sh/strapi-plugin-ckeditor @types/react @user/_package torch],
      "pypi" => %w[Torch torch zope.interface],
      "rubygems" => %w[.cat rack-test], "alpm" => %w[libc++],
      "go" => %w[golang.org/x/mod], "custom" => %w[foo:bar]
    }
    assert_equal expected.transform_values(&:size), ranks.counts
    expected.each do |ecosystem, names|
      page = Pagy.new(count: names.size, page: 1, limit: names.size)
      assert_equal names, ranks.packages(ecosystem, page, "name").map(&:name)
      assert_equal names.sort, ranks.packages(ecosystem, page, "dependents").map(&:name).sort
    end
    assert_equal 2, ClickhouseDependentRepositories.new("npm", "!!END", client: @client).count
  end

  test "ignore exact dependency directories before combining flags and ranking packages" do
    execute(<<~SQL)
      INSERT INTO manifests (id, repository_id, kind, filepath) VALUES
      (21, 1, 'manifest', 'node_modules/foo/package.json'),
      (22, 2, 'manifest', 'app/bower_components/foo/bower.json'),
      (23, 1, 'manifest', 'app/package.json'),
      (24, 2, 'manifest', 'my_node_modules/package.json'),
      (25, 3, 'manifest', 'Node_Modules/foo/package.json')
    SQL
    execute(<<~SQL)
      INSERT INTO dependencies (id, manifest_id, ecosystem, package_name, kind) VALUES
      (21, 21, 'npm', 'shared', 'development'),
      (22, 22, 'bower', 'ignored', 'runtime'),
      (23, 23, 'npm', 'shared', 'runtime'),
      (24, 24, 'npm', 'shared', 'development'),
      (25, 25, 'npm', 'shared', 'runtime')
    SQL
    rebuild

    rows = @client.query("SELECT id, dependency_flags FROM dependent_repositories WHERE package_name = 'shared' ORDER BY id")
    assert_equal [[1, 4], [2, 2], [3, 4]], rows.map { |row| row.values_at("id", "dependency_flags").map(&:to_i) }
    assert_empty @client.query("SELECT package_name FROM usage_rankings WHERE ecosystem = 'bower'")
    assert_equal 3, @client.query("SELECT dependents_count FROM usage_rankings WHERE package_name = 'shared'").sole["dependents_count"].to_i
  end

  test "one repository per package across live manifests, scoped to ecosystem and exact name" do
    rebuild
    assert_equal 3, dependents.count
    assert_equal [1, 2, 3], dependents.ids
    assert_equal [2], dependents("Torch").ids
    assert_equal 0, dependents("tag-only").count
    assert_empty dependents("orphan").ids
    assert_empty dependents("' OR 1=1").ids
    assert_equal [2, 3, 1], dependents.ids(sort: "full_name")
    assert_equal [3, 2, 1], dependents.ids(sort: "stargazers_count")
    assert_equal [2, 3, 1], dependents.ids(sort: "full_name,stargazers_count", order: "asc,desc")
    assert_equal [3], dependents.ids(sort: "full_name", page: 2, per_page: 1)
    assert_empty dependents.ids(page: 4, per_page: 1)
    assert_equal [2, 3], dependents(after_id: 1).ids
    assert_equal [1], dependents(fork: false, archived: false).ids
    assert_equal 1, dependents(starred: true).count
    assert_equal 3, dependents(starred: false).count
    assert_equal [2], dependents(min_stars: 10).ids
    assert_equal [1, 2, 3], dependents.ids(sort: "id; SELECT 1")
    assert_equal [1, 2, 3], dependents.ids(sort: "full_name", order: "asc; SELECT 1")
  end

  test "publish each declaration with its own requirement and kinds on one repository row" do
    execute(<<~SQL)
      INSERT INTO manifests (id, repository_id, kind) VALUES
        (30, 1, 'manifest'), (31, 1, 'lockfile'), (32, 1, NULL);
      INSERT INTO dependencies (id, manifest_id, ecosystem, package_name, requirements, kind) VALUES
        (30, 30, 'npm', 'react', '^16.13.1', 'runtime'),
        (31, 31, 'npm', 'react', '16.13.1', 'development'),
        (32, 30, 'npm', 'react', '^16.13.1', 'runtime'),
        (33, 32, 'npm', 'react', NULL, NULL),
        (34, 30, 'npm', 'react', '', 'peer')
    SQL
    rebuild
    result = @client.query(<<~SQL)
      SELECT id, length(declarations) AS entries,
             arrayExists(d -> d.requirements = '16.13.1' AND d.manifest_kind = 'manifest', declarations) AS crossed
      FROM dependent_repositories WHERE ecosystem = 'npm' AND package_name = 'react'
    SQL
    assert_equal [[1, 5, 0]], result.pluck("id", "entries", "crossed")

    rows = @client.query(<<~SQL)
      SELECT d.requirements AS requirement, d.manifest_kind AS source, d.kind AS kind
      FROM dependent_repositories ARRAY JOIN declarations AS d
      WHERE ecosystem = 'npm' AND package_name = 'react'
    SQL
    expected = [
      ["^16.13.1", "manifest", "runtime"], ["^16.13.1", "manifest", "runtime"],
      ["16.13.1", "lockfile", "development"], [nil, nil, nil], ["", "manifest", "peer"]
    ]
    assert_equal expected.tally, rows.pluck("requirement", "source", "kind").tally

    column = @client.query(<<~SQL).sole
      SELECT type, compression_codec FROM system.columns
      WHERE database = currentDatabase() AND table = 'dependent_repositories' AND name = 'declarations'
    SQL
    type = "Array(Tuple(requirements Nullable(String), manifest_kind LowCardinality(Nullable(String)), kind LowCardinality(Nullable(String))))"
    assert_equal [type, "CODEC(ZSTD(3))"], column.values_at("type", "compression_codec")
  end

  test "host and declaration filters match the same observation across rebuilds" do
    execute(<<~SQL)
      INSERT INTO repositories (id, host_id, full_name, language) VALUES (6, 42, 'org/six', 'Ruby');
      INSERT INTO manifests (id, repository_id, kind, tag_id) VALUES
        (20, 6, 'manifest', NULL), (21, 6, 'lockfile', NULL), (22, 6, 'manifest', 7);
      INSERT INTO dependencies (id, manifest_id, ecosystem, package_name, kind) VALUES
        (20, 20, 'rubygems', 'activesupport', 'runtime'),
        (21, 21, 'rubygems', 'activesupport', 'development'),
        (22, 22, 'rubygems', 'activesupport', 'development'),
        (23, 20, 'rubygems', 'activesupport', 'runtime')
    SQL
    rebuild
    query = <<~SQL
      SELECT id, bitTest(dependency_flags, 2) AS manifest_runtime,
             bitTest(dependency_flags, 1) AS manifest_development,
             bitTest(dependency_flags, 5) AS lockfile_development
      FROM dependent_repositories
      WHERE ecosystem = 'rubygems' AND package_name = 'activesupport' AND host_id = 42
    SQL
    lookup = ->(**filters) { ClickhouseDependentRepositories.new("rubygems", "activesupport", client: @client, **filters) }
    assert_equal [6], lookup.call(host_id: 42, kind: "runtime", file_kind: "manifest").ids
    assert_equal 1, lookup.call(file_kind: "lockfile").count
    assert_empty lookup.call(kind: "development", file_kind: "manifest").ids
    assert_empty lookup.call(host_id: 43).ids
    assert_equal [6], lookup.call(language: "rUbY").ids
    assert_equal 0, lookup.call(language: "Python").count

    fields = %w[id manifest_runtime manifest_development lockfile_development]
    assert_equal [[6, 1, 0, 1]], @client.query(query).pluck(*fields)

    execute("INSERT INTO #{@mirror}.dependencies (id, _peerdb_is_deleted, _peerdb_version) VALUES (21, 1, 2)")
    rebuild
    assert_equal [[6, 1, 0, 0]], @client.query(query).pluck(*fields)
  end

  test "refuses to overwrite a scratch database left by another build" do
    execute("CREATE TABLE #{@scratch}.existing (id Int64) ENGINE=Memory")
    error = assert_raises(Faraday::Error) { rebuild }
    assert_includes error.response_body, "Scratch database must be empty"
  end

  test "deletes and changes replace membership at publication and a failed rebuild preserves both generations" do
    rebuild
    execute("INSERT INTO #{@mirror}.repositories (id, _peerdb_is_deleted, _peerdb_version) VALUES (2, 1, 2)")
    execute("INSERT INTO #{@mirror}.manifests (id, _peerdb_is_deleted, _peerdb_version) VALUES (14, 1, 2)")
    execute("INSERT INTO #{@mirror}.dependencies (id, _peerdb_is_deleted, _peerdb_version) VALUES (2, 1, 2)")
    execute(<<~SQL)
      INSERT INTO #{@mirror}.dependencies (id, manifest_id, ecosystem, package_name, _peerdb_version)
      VALUES (25000000001, 11, 'PyPI', 'new', 2)
    SQL
    assert_equal 3, dependents.count
    rebuild
    assert_equal 0, dependents.count
    assert_empty dependents.ids
    assert_equal [1], dependents("new").ids
    execute("TRUNCATE TABLE #{@mirror}.dependencies")
    error = assert_raises(Faraday::Error) { rebuild }
    assert_includes error.response_body, "Empty dependent repository rebuild"
    assert_equal 1, dependents("new").count
    rows = @client.query("SELECT count() AS n FROM dependent_repositories_previous WHERE ecosystem='pypi' AND package_name='torch'")
    assert_equal 3, Integer(rows.first.fetch("n"))
  end
end
