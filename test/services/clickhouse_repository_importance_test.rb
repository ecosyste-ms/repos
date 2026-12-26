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
      yield sql if block_given?
      @admin.post do |request|
        request.params.update(database: @database, session_id: session, param_source: @database,
                              param_packages: @database, param_repos: @database, param_min_host: 500, **params)
        request.body = sql
      end.body
    end.last.strip
  end

  def publish(uuid, minimum: 1, &block)
    stage("2_publish", param_candidate: uuid, param_min_rows: minimum, param_min_critical: 1, &block)
  end

  def generation(table)
    execute("SELECT uuid FROM system.tables WHERE database=currentDatabase() AND name='#{table}'").body.strip
  end

  test "labels use the public population and preserve tied ranks" do
    publish(stage("1_build"))
    sql = Rails.root.join("lib/clickhouse/rebuild_importance/3_export_badges.sql").read
    labels = Dir.mktmpdir do |dir|
      path = File.join(dir, "badges.bin")
      File.binwrite(path, execute(sql).body)
      RepositoryBadges.new(path).labels([1, 5, 8, 9, 11])
    end
    assert_equal({ 5 => { critical: true, tenths: 0 }, 8 => { critical: true, tenths: 1 },
                   9 => { critical: false, tenths: 1 } }, labels)
  end

  test "sync sweeps skip fresh repositories and keep critical work out of the weekly batch" do
    publish(stage("1_build"))
    SidekiqUniqueJobs.config.stubs(:lock_prefix).returns("important-sync:#{SecureRandom.uuid}")
    SyncImportantRepositoryWorker.clear
    keys = %w[critical interesting].map { |group| "repositories:importance_sync:#{group}" }
    REDIS.del(*keys)
    host = create(:github_host)
    [1, 4, 5, 8, 9, 10].each do |id|
      create(:repository, id: id, host: host, private: false, last_synced_at: 8.days.ago)
    end
    Repository.where(id: [1, 5]).update_all(last_synced_at: 1.hour.ago)
    Repository.where(id: [4, 8]).update_all(last_synced_at: 2.days.ago)
    stub_const(RepositoryImportance, :SYNC_BATCHES, { "critical" => 2, "interesting" => 2 }) do
      2.times do
        %w[critical interesting].each do |group|
          RepositoryImportance.enqueue_sync_batch(group, client: @client, database: @database)
        end
      end
    end
    assert_equal [[8, "critical"], [9, "interesting"], [10, "critical"]], SyncImportantRepositoryWorker.jobs.pluck("args").sort
    assert_equal ["0", "0"], REDIS.mget(*keys)
  ensure
    SyncImportantRepositoryWorker.clear
    REDIS.del(*keys) if keys
  end

  test "only one publisher can exchange the same validated generation" do
    first = stage("1_build")
    publish(first)
    second = stage("1_build")
    assert_raises(Faraday::Error) do
      publish(second) do |sql|
        publish(second) if sql.include?("RENAME TABLE repository_importance_build TO")
      end
    end
    assert_equal second, generation("repository_importance")
    assert_equal first, generation("repository_importance_previous")
  end

  test "a delayed publisher cannot exchange a subsequent candidate" do
    first = stage("1_build")
    next_uuid = nil
    error = assert_raises(Faraday::ServerError) do
      publish(first) do |sql|
        next unless sql.include?("RENAME TABLE repository_importance_build TO")

        publish(first)
        next_uuid = stage("1_build")
      end
    end
    assert_includes error.response_body, "Unexpected claimed importance candidate"
    assert_equal first, generation("repository_importance")
    assert_equal next_uuid, generation("repository_importance_publishing")
  end

  test "a build without display scores cannot replace the published list" do
    first = stage("1_build")
    publish(first)
    candidate = stage("1_build")
    execute("ALTER TABLE repository_importance_build DROP COLUMN display_score")

    error = assert_raises(Faraday::Error) { publish(candidate) }
    assert_includes error.response_body, "display_score"
    assert_equal first, generation("repository_importance")
    assert_equal candidate, generation("repository_importance_build")
  end

  test "published rankings paginate and filter by classification" do
    publish(stage("1_build"))
    first = Pagy::Countless.new(page: 1, limit: 1)
    second = Pagy::Countless.new(page: 2, limit: 1)
    assert_equal [8], RepositoryImportance.ranked("top", first, client: @client, database: @database).keys
    assert_equal 2, first.next
    assert_equal [9], RepositoryImportance.ranked("top", second, client: @client, database: @database).keys
    assert_nil second.next
    critical = RepositoryImportance.ranked("critical", Pagy::Countless.new, client: @client, database: @database)
    assert_equal [5, 8, 10], critical.keys.sort
  end

  test "equal display scores use global rank then repository id" do
    execute(<<~SQL)
      INSERT INTO repositories (id,full_name,stargazers_count) VALUES
        (12,'other/first',100), (13,'other/tied',100)
    SQL
    execute("INSERT INTO packages (id,registry_id,repository_id,name,dependent_repos_count) VALUES (31,1,12,'other/first',1)")
    publish(stage("1_build"))
    rows = RepositoryImportance.ranked("top", Pagy::Countless.new, client: @client, database: @database)
    assert_equal [8, 12, 9, 13], rows.keys
    assert_equal [2, 1, 2, 2], rows.values.pluck(:global_rank)
    score = execute("SELECT display_score FROM repository_importance WHERE repository_id=12").body.to_f
    assert_in_delta 1.0 / 1002.5, score, 1e-12
  end

  test "ranked usage excludes dependent fallback even at 100 dependents" do
    execute(<<~SQL)
      INSERT INTO packages (id,registry_id,repository_id,name,dependent_repos_count,downloads,rankings)
      VALUES (31,1,9,'org/tie',100,50,'{"dependent_repos_count":0.1,"downloads":0.5}')
    SQL
    publish(stage("1_build"))
    score = execute("SELECT display_score FROM repository_importance WHERE repository_id=9").body.to_f
    assert_in_delta 1.0 / 1001.5 + 1.0 / 1002, score, 1e-12
  end

  test "normalised usage can outweigh distribution coverage without changing global rank" do
    execute(<<~SQL)
      INSERT INTO packages (id,registry_id,repository_id,name,downloads,dependent_packages_count,rankings) VALUES
        (31,1,9,'org/used',50,5,'{"downloads":2,"dependent_packages_count":3}')
    SQL
    publish(stage("1_build"))
    rows = RepositoryImportance.ranked("top", Pagy::Countless.new, client: @client, database: @database)
    assert_equal [9, 8], rows.keys
    assert_equal [1, 1], rows.values.pluck(:global_rank)
    refute rows[9][:critical]
    assert_equal 2.5, rows[9][:package_usage_percent]
  end

  test "missing usage falls back to dependent rank at 100 dependents" do
    execute(<<~SQL)
      INSERT INTO packages (id,registry_id,repository_id,name,dependent_repos_count) VALUES
        (31,1,4,'org/tool',100), (32,1,5,'other/app',99)
    SQL
    publish(stage("1_build"))
    scores = execute("SELECT display_score FROM repository_importance WHERE repository_id IN (4,5) ORDER BY repository_id").body.lines.map(&:to_f)
    assert_in_delta 0.5 / 1002.5 + 1.0 / 1001, scores.first, 1e-12
    assert_in_delta 0.5 / 1001, scores.last, 1e-12
  end

  test "keeps internal Go usage interesting, counts distribution lineages and includes star ties" do
    publish(stage("1_build"))
    importance = RepositoryImportance.find(8, client: @client, database: @database)
    assert_equal ["distribution_and_high_attention"], importance[:critical_reasons]
    assert_equal 0, importance[:attention_percent]
    assert_nil importance[:package_usage_percent]
    assert_equal 1, importance[:global_rank]
    assert importance[:top_one_percent]
    assert_nil RepositoryImportance.find(11, client: @client, database: @database)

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
    blocked = assert_raises(Faraday::ServerError) { stage("1_build") }
    assert_includes blocked.response_body, "Existing importance build requires inspection"
    assert_equal "0", execute("SELECT critical FROM repository_importance WHERE repository_id=1").body.strip
    publish(second)
    assert_equal "1", execute("SELECT critical FROM repository_importance WHERE repository_id=1").body.strip
    assert_equal "0", execute("SELECT critical FROM repository_importance_previous WHERE repository_id=1").body.strip
  end

  test "DEB derivatives share one upstream vote with Debian and Ubuntu" do
    execute(%q{INSERT INTO registries (id,ecosystem,metadata) VALUES (6,'DEB','{"lifecycle":{"rolling":true}}')})
    execute("INSERT INTO packages (id,registry_id,repository_id,clickhouse_upstream_repository_id,name) VALUES (30,6,6,4,'tool'),(31,6,6,3,'other'),(32,6,6,NULL,'unknown')")
    publish(stage("1_build"))
    assert_equal "3\t1\n4\t1\n", execute("SELECT repository_id,families FROM repository_importance WHERE repository_id IN (3,4,6) ORDER BY repository_id").body
  end

  test "zero percentiles require positive measurements and negative counts cannot inflate global rank" do
    execute("INSERT INTO registries (id,ecosystem) VALUES (6,'npm')")
    execute(<<~SQL)
      INSERT INTO packages (id,registry_id,repository_id,name,downloads,dependent_packages_count,dependent_repos_count,rankings) VALUES
        (30,6,2,'best',12,3,-2,'{"downloads":0,"dependent_packages_count":0}'),
        (31,6,3,'missing',12,0,0,'{"downloads":0,"dependent_packages_count":0}'),
        (32,6,6,'removed',12,3,0,'{"downloads":0,"dependent_packages_count":0}')
    SQL
    execute("INSERT INTO packages (id,registry_id,repository_id,status,_peerdb_version) VALUES (32,6,6,'removed',1)")
    publish(stage("1_build"))
    assert_equal "2\t0\t2\t1\t0\n", execute("SELECT repository_id,package_percent,reasons,score,top_one FROM repository_importance WHERE repository_id IN (2,3,6)").body
  end

  test "hosts at the threshold do not compete with the shared forge pool" do
    execute("INSERT INTO hosts (id,name,kind) VALUES (3,'small.example','GitHub')")
    execute("INSERT INTO repositories (id,full_name,host_id,stargazers_count) VALUES (12,'small/app',3,2)")
    publish(stage("1_build", param_min_host: 4))
    assert_equal "1", execute("SELECT high_attention FROM repository_importance WHERE repository_id=12").body.strip
  end

  test "missing hosts and an unresolved global cutoff stop a build" do
    execute("INSERT INTO repositories (id,full_name,host_id,stargazers_count) VALUES (12,'small/app',3,2)")
    error = assert_raises(Faraday::ServerError) { stage("1_build") }
    assert_includes error.response_body, "Missing starred host"
    execute("INSERT INTO hosts (id,name,kind) VALUES (3,'small.example','gitlab')")
    execute("INSERT INTO repositories (id,full_name) SELECT number+1000,concat('empty/',toString(number)) FROM numbers(1000)")
    error = assert_raises(Faraday::ServerError) { stage("1_build") }
    assert_includes error.response_body, "Insufficient scored repositories"
  end

  test "an interrupted exchange preserves the old generation under the publishing name" do
    first = stage("1_build")
    publish(first)
    second = stage("1_build")
    publish(second) { |sql| break if sql.include?("DROP TABLE IF EXISTS repository_importance_previous") }
    assert_raises(Faraday::ServerError) { stage("1_build") }
    assert_equal first, generation("repository_importance_publishing")
    assert_equal second, generation("repository_importance")
  end

  test "distribution packaging trees and future suites do not count as upstream inclusion" do
    execute(<<~SQL)
      INSERT INTO hosts (id,name,kind) VALUES (3,'salsa.debian.org','gitlab'),(4,'gitlab.archlinux.org','gitlab')
    SQL
    execute(<<~SQL)
      INSERT INTO repositories (id,host_id,full_name) VALUES
        (12,3,'team/tool'),(13,1,'conda-forge/project-feedstock'),(14,1,'flathub/org.example.App'),
        (15,4,'archlinux/packaging/packages/tool'),(16,1,'other/future')
    SQL
    execute(<<~SQL)
      INSERT INTO registries (id,ecosystem,metadata) VALUES
        (6,'conda','{}'),(7,'flathub','{}'),(8,'arch','{"kind":"official"}'),
        (9,'deb','{"lifecycle":{"release_date":"2098-01-01","support_end":"2099-01-01"}}')
    SQL
    execute(<<~SQL)
      INSERT INTO packages (id,registry_id,repository_id,clickhouse_upstream_repository_id,name) VALUES
        (30,2,6,12,'tool'),(31,6,13,NULL,'project'),(32,7,14,NULL,'org.example.App'),
        (33,8,15,NULL,'tool'),(34,9,6,16,'future')
    SQL
    publish(stage("1_build"))
    assert_equal "0", execute("SELECT count() FROM repository_importance WHERE repository_id BETWEEN 12 AND 16").body.strip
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
