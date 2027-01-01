require "test_helper"

class GithubTreesTest < ActionDispatch::IntegrationTest
  setup do
    @old_secret = ENV["PARSER_TREE_SECRET"]
    ENV["PARSER_TREE_SECRET"] = "test-key"
    @repo = create(:github_repository, default_branch: "main", private: false)
    freeze_time
    @now = Time.now.to_i
    @headers = { "X-Tree-Signature" => "#{@now}:#{sign("tree:#{@repo.id}:#{@now}")}" }
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil)
  end

  teardown { ENV["PARSER_TREE_SECRET"] = @old_secret }

  def sign(message)
    OpenSSL::HMAC.hexdigest("SHA256", "test-key", message)
  end

  test "signs the repository and exact branch archive on submission" do
    url = @repo.download_url
    request = stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: url },
      headers: { "X-Repository-Tree" => "#{@repo.id}:#{@now}:#{sign("job:#{@repo.id}:#{@now}:#{url}")}" })
      .to_return(body: { status: "pending", id: "abc" }.to_json)
    @repo.parse_dependencies
    assert_requested request
    assert_equal "abc", @repo.reload.dependency_job_id
  end

  test "requires a valid signature and visible repository" do
    get internal_github_tree_path(@repo.id)
    assert_response :not_found
    get internal_github_tree_path(@repo.id), headers: { "X-Tree-Signature" => "#{@now}:wrong" }
    assert_response :not_found
    @repo.update_column(:private, true)
    get internal_github_tree_path(@repo.id), headers: @headers
    assert_response :not_found
  end

  test "rejects expired and disabled credentials before contacting GitHub" do
    travel 6.minutes do
      get internal_github_tree_path(@repo.id), headers: @headers
      assert_response :not_found
    end
    ENV.delete("PARSER_TREE_SECRET")
    get internal_github_tree_path(@repo.id), headers: @headers
    assert_response :not_found
    request = stub_request(:post, "#{PARSER_DOMAIN}/api/v1/jobs").with(query: { url: @repo.download_url })
      .with { |req| !req.headers.key?("X-Repository-Tree") }.to_return(body: { status: "pending", id: "abc" }.to_json)
    @repo.parse_dependencies
    assert_requested request
  end

  test "requires current public visibility before resolving the branch" do
    stub_request(:get, "https://api.github.com/repos/#{@repo.full_name}").to_return(
      { body: { private: true, visibility: "private" }.to_json },
      { body: { private: false, visibility: "internal" }.to_json },
      { body: "{}" }
    )
    3.times do
      get internal_github_tree_path(@repo.id), headers: @headers
      assert_response :unprocessable_entity
    end
  end

  test "declines the tree request when the token pool is paused" do
    Hosts::Github.any_instance.stubs(:fetch_random_token).raises(GithubRateLimitUnavailable.new(60))
    get internal_github_tree_path(@repo.id), headers: @headers
    assert_response :unprocessable_entity
  end

  test "does not retry GitHub timeouts on the web thread" do
    stub_request(:get, "https://api.github.com/repos/#{@repo.full_name}")
      .to_return(body: { private: false, visibility: "public" }.to_json)
    request = stub_request(:get, "https://api.github.com/repos/#{@repo.full_name}/commits/heads/main").to_timeout
    get internal_github_tree_path(@repo.id), headers: @headers
    assert_response :unprocessable_entity
    assert_requested request, times: 1
    assert_includes Octokit.middleware.handlers.map(&:klass), Faraday::Retry::Middleware
  end

  test "failed fallback preserves dependencies and a complete empty result removes them" do
    url = "#{PARSER_DOMAIN}/api/v1/jobs"
    file = { path: "sub/package.json", ecosystem: "npm", kind: "manifest", dependencies: [{ name: "react" }] }
    stub_request(:post, url).with(query: { url: @repo.download_url }).to_return(
      { body: { status: "complete", results: { manifests: [file] } }.to_json },
      { body: { status: "error", results: { error: "incomplete GitHub blob" } }.to_json },
      { body: { status: "complete", results: { manifests: [] } }.to_json }
    )
    @repo.parse_dependencies
    manifest = @repo.manifests.reload.sole
    assert_equal "react", manifest.dependencies.sole.package_name
    parsed_at = @repo.reload.dependencies_parsed_at
    travel 1.minute
    @repo.parse_dependencies
    assert_equal parsed_at, @repo.reload.dependencies_parsed_at
    assert_equal "react", manifest.reload.dependencies.sole.package_name
    @repo.parse_dependencies
    assert_empty @repo.manifests.reload
    refute Dependency.exists?(manifest_id: manifest.id)
    assert_operator @repo.reload.dependencies_parsed_at, :>, parsed_at
  end

  test "pins the recursive tree to a commit and rejects truncated results" do
    @repo.update_column(:default_branch, "feature/x")
    base = "https://api.github.com/repos/#{@repo.full_name}"
    stub_request(:get, base).to_return(body: { private: false, visibility: "public" }.to_json)
    commit = "a" * 40
    stub_request(:get, "#{base}/commits/heads/feature%2Fx").with(headers: { "Accept" => "application/vnd.github.sha" })
      .to_return(body: commit, headers: { "Content-Type" => "text/plain" })
    file = { path: "src/package.json", sha: "b" * 40, size: 2 }
    tree = [file.merge(type: "blob", mode: "100644"), { path: "src", type: "tree" }]
    stub_request(:get, "#{base}/git/trees/#{commit}").with(query: { recursive: "true" })
      .to_return(*[true, false].map { |truncated| { body: { truncated: truncated, tree: tree }.to_json } })
    get internal_github_tree_path(@repo.id), headers: @headers
    assert_response :unprocessable_entity
    get internal_github_tree_path(@repo.id), headers: @headers
    assert_response :success
    assert_equal({ "url" => @repo.download_url, "commit" => commit, "complete" => true, "tree" => [file.stringify_keys] }, response.parsed_body)
    assert_includes response.headers["Cache-Control"], "no-store"
  end
end
