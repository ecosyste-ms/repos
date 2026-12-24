require "test_helper"
require_relative "../support/topic_mirror"

class ClickhouseRepositoryImportanceTest < ActiveSupport::TestCase
  include TopicMirror

  setup do
    setup_clickhouse
    execute("CREATE TABLE hosts (id Int64, name Nullable(String), kind Nullable(String), _peerdb_is_deleted UInt8, _peerdb_version UInt64) ENGINE=ReplacingMergeTree(_peerdb_version) ORDER BY id")
    execute("INSERT INTO hosts (id,name,kind) VALUES (1,'GitHub','github'), (2,'gitlab.com','gitlab')")
    execute("CREATE TABLE registries (id Int64, ecosystem Nullable(String), metadata Nullable(String), _peerdb_is_deleted UInt8, _peerdb_version UInt64) ENGINE=ReplacingMergeTree(_peerdb_version) ORDER BY id")
    execute(<<~SQL)
      INSERT INTO registries (id,ecosystem,metadata) VALUES
        (1,'Go','{}'), (2,'Debian','{"lifecycle":{"support_end":"2099-01-01"}}'),
        (3,'Ubuntu','{"lifecycle":{"support_end":"2099-01-01"}}'), (4,'Homebrew','{}'),
        (5,'Alpine','{"lifecycle":{"support_end":"2001-01-01"}}')
    SQL
    execute(<<~SQL)
      CREATE TABLE packages (
        id Int64, registry_id Nullable(Int32), repository_id Nullable(Int64), clickhouse_upstream_repository_id Nullable(Int64),
        status Nullable(String) DEFAULT 'active', name Nullable(String), rankings Nullable(String),
        critical Nullable(Bool), downloads Nullable(Int64), dependent_repos_count Nullable(Int32),
        dependent_packages_count Nullable(Int32), docker_downloads_count Nullable(Int64),
        _peerdb_is_deleted UInt8, _peerdb_version UInt64
      ) ENGINE=ReplacingMergeTree(_peerdb_version) ORDER BY id
    SQL
    execute(<<~SQL)
      CREATE TABLE dependent_repositories (ecosystem String, package_name String, id Int64, fork Nullable(Bool), archived Nullable(Bool))
      ENGINE=MergeTree ORDER BY (ecosystem,package_name,id)
    SQL
    execute(<<~SQL)
      INSERT INTO repositories (id,full_name,stargazers_count,host_id) VALUES
        (1,'org/library',1,1), (2,'ORG/client',0,1), (3,'org/other',0,2), (4,'org/tool',0,1),
        (5,'other/app',0,1), (6,'org/packaging',0,1), (7,'Homebrew/homebrew-core',0,1),
        (8,'org/popular',100,1), (9,'org/tie',100,1), (10,'org/external',1,1)
    SQL
    execute("INSERT INTO repositories (id,full_name,stargazers_count) SELECT number+100,concat('other/',toString(number)),0 FROM numbers(100)")
    execute("INSERT INTO repositories (id,full_name,stargazers_count,private,_peerdb_version) VALUES (11,'org/hidden',999,false,1),(11,'org/hidden',999,true,2)")
    execute(<<~SQL)
      INSERT INTO packages (id,registry_id,repository_id,clickhouse_upstream_repository_id,name) VALUES
        (1,2,6,4,'tool'), (2,3,6,4,'tool'), (3,5,4,NULL,'tool'), (4,4,7,NULL,'core'),
        (5,2,6,5,'app'), (6,4,5,NULL,'app'), (7,4,8,NULL,'popular')
    SQL
    execute(<<~SQL)
      INSERT INTO packages (id,registry_id,repository_id,name,dependent_repos_count,dependent_packages_count,rankings)
      SELECT id+20,1,id,full_name,1,3,'{"dependent_repos_count":0.1,"dependent_packages_count":0.5}'
      FROM repositories FINAL WHERE id IN (1,10)
    SQL
    execute("INSERT INTO dependent_repositories VALUES ('go','org/library',2,false,false),('go','org/external',3,false,false)")
  end

  teardown { teardown_clickhouse }

  def stage(file, params = {})
    session = SecureRandom.hex(8)
    Rails.root.join("lib/clickhouse/rebuild_importance", "#{file}.sql").read.split(";").reject(&:blank?).map do |sql|
      @admin.post do |request|
        request.params.update(database: @database, session_id: session, param_source: @database,
                              param_packages: @database, param_repos: @database, param_min_host: 500, **params)
        request.body = sql
      end.body
    end.last.strip
  end

  def publish(uuid, minimum: 1)
    stage("2_publish", param_candidate: uuid, param_min_rows: minimum, param_min_critical: 1)
  end

  test "keeps internal Go usage interesting, counts distribution lineages and includes star ties" do
    publish(stage("1_build"))
    rows = execute(<<~SQL).body.lines.map { |line| line.split.map(&:to_i) }
      SELECT repository_id, families, internal_usage, reasons, critical, interesting, top_one
      FROM repository_importance ORDER BY repository_id
    SQL
    assert_equal [
      [1, 0, 1, 0, 0, 1, 0],
      [4, 1, 0, 0, 0, 1, 0],
      [5, 2, 0, 4, 1, 1, 0],
      [8, 1, 0, 8, 1, 1, 1],
      [9, 0, 0, 0, 0, 1, 1],
      [10, 0, 0, 2, 1, 1, 0]
    ], rows
  end

  test "rejects incomplete or stale candidates and retains the prior generation" do
    first = stage("1_build")
    publish(first)
    execute("INSERT INTO packages (id,registry_id,repository_id,name,dependent_repos_count) VALUES (18,1,1,'org/library/v2',1)")
    execute("INSERT INTO dependent_repositories VALUES ('go','org/library/v2',5,false,false)")
    second = stage("1_build")
    stale = assert_raises(Faraday::ServerError) { publish(first) }
    assert_includes stale.response_body, "Unexpected importance candidate"
    incomplete = assert_raises(Faraday::ServerError) { publish(second, minimum: 100) }
    assert_includes incomplete.response_body, "Incomplete importance candidate"
    assert_equal "0", execute("SELECT critical FROM repository_importance WHERE repository_id=1").body.strip
    publish(second)
    assert_equal "1", execute("SELECT critical FROM repository_importance WHERE repository_id=1").body.strip
    assert_equal "0", execute("SELECT critical FROM repository_importance_previous WHERE repository_id=1").body.strip
  end

  test "preserves usage when Go counts disagree or a consumer is missing" do
    execute("INSERT INTO repositories (id,full_name,host_id,_peerdb_version) VALUES (3,'org/other',1,1)")
    execute("INSERT INTO dependent_repositories VALUES ('go','org/library',3,true,false)")
    execute("INSERT INTO packages (id,registry_id,repository_id,name,dependent_repos_count) VALUES (18,1,10,'org/external/v2',1)")
    execute("INSERT INTO dependent_repositories VALUES ('go','org/external/v2',999,false,false)")
    publish(stage("1_build"))
    assert_equal "2", execute("SELECT count() FROM repository_importance WHERE repository_id IN (1,10) AND critical").body.strip
  end

  test "an empty dependency source cannot replace the current generation" do
    publish(stage("1_build"))
    execute("TRUNCATE TABLE dependent_repositories")
    error = assert_raises(Faraday::ServerError) { stage("1_build") }
    assert_includes error.response_body, "Missing Go dependency coverage"
    assert_equal "1", execute("SELECT internal_usage FROM repository_importance WHERE repository_id=1").body.strip
  end
end
