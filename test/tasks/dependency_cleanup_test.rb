require "test_helper"
require "rake"

class DependencyCleanupTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("dependencies:reparse_suspects")
    @task = Rake::Task["dependencies:reparse_suspects"]
    @repository = create(:repository)
    @before = ENV.slice("REPOSITORY_IDS", "ENQUEUE")
    ENV["REPOSITORY_IDS"] = @repository.id.to_s
    ENV.delete("ENQUEUE")
  end

  teardown do
    ENV.delete("REPOSITORY_IDS")
    ENV.delete("ENQUEUE")
    ENV.update(@before)
  end

  def add(path, ecosystem, *names, sha: nil)
    manifest = create(:manifest, repository: @repository, filepath: path, ecosystem: ecosystem, sha: sha)
    names.each { |name| create(:dependency, manifest: manifest, repository: @repository, ecosystem: ecosystem, package_name: name) }
  end

  def report
    capture_io { @task.execute }.first.lines.map { |line| JSON.parse(line) }
  end

  test "preview reads raw names, scopes comments to the correct files and never changes rows" do
    add("package.json", "npm", "#alias", "-", "bad\nname")
    add("lib/go.sum", "Go", "# comment", "// note", "example.com/project")
    add("go.mod", "go", "# other")
    add("PKGBUILD", "ALPM", "#")
    ParseDependenciesWorker.expects(:perform_async).never
    assert_no_difference("Dependency.count") do
      row = report.sole
      assert_equal "preview", row["action"]
      assert_equal [["package.json", 1], ["lib/go.sum", 2], ["PKGBUILD", 1]],
        row["manifests"].map { |m| m.values_at("path", "declarations") }
    end
  end

  test "enqueue once per requested repository and recheck the live declarations" do
    add("go.sum", "go", "# comment", "// note")
    ENV["REPOSITORY_IDS"] = [@repository.id, @repository.id].join(",")
    ENV["ENQUEUE"] = "1"
    ParseDependenciesWorker.expects(:perform_async).once.with(@repository.id).returns("job")
    assert_equal "queued", report.sole["action"]
    @repository.update_column(:dependency_job_id, "existing")
    assert_equal "in_progress", report.sole["action"]
    @repository.manifests.first.dependencies.delete_all
    assert_empty report
  end

  test "ignore tag history and repositories outside the requested set" do
    tag = create(:tag, repository: @repository)
    history = create(:manifest, repository: nil, tag: tag, filepath: "go.sum")
    create(:dependency, repository: @repository, manifest: history, ecosystem: "go", package_name: "// comment")
    other = create(:repository)
    manifest = create(:manifest, repository: other, filepath: "PKGBUILD")
    create(:dependency, repository: other, manifest: manifest, ecosystem: "ALPM", package_name: "#")

    ENV["ENQUEUE"] = "1"
    ParseDependenciesWorker.expects(:perform_async).never
    assert_empty report
  end

  test "flag manifests with a stored SHA for manual review" do
    add("PKGBUILD", "alpm", "#", sha: "abc")
    ENV["ENQUEUE"] = "1"
    ParseDependenciesWorker.expects(:perform_async).never
    assert_equal "check_sha", report.sole["action"]
  end
end
