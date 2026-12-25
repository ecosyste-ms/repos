require 'test_helper'

class RepositoriesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @host = create(:host, name: 'GitHub', url: 'https://github.com', kind: 'github')
    @owner = create(:owner, host: @host, login: 'ecosyste-ms')
    @hidden_owner = create(:owner, host: @host, login: 'hidden-owner', hidden: true)
    @repository = create(:repository, host: @host, full_name: 'ecosyste-ms/repos', owner: @owner.login)
    @hidden_repository = create(:repository, host: @host, full_name: 'hidden-owner/repo', owner: @hidden_owner.login)
  end

  test 'get a repository for a host' do
    get host_repository_path(host_id: @host.name, id: @repository.full_name)
    assert_response :success
    assert_template 'repositories/show', file: 'repositories/show.html.erb'
  end

  test 'the importance link requires a visible listing' do
    @repository.update!(private: false)
    path = host_repository_path(@host, @repository)
    link = repository_importance_path(@host, @repository)
    get path
    assert_select 'a[href=?]', link

    @repository.update_column(:owner, ' ')
    get path
    assert_response :success
    assert_select 'a[href=?]', link, count: 0
  end

  test 'importance badges link to the breakdown on repository pages' do
    @repository.update!(private: false)
    RepositoryImportance.expects(:labels).with([@repository.id]).returns(@repository.id => { critical: true, tenths: 1 })
    get host_repository_path(@host, @repository)
    assert_response :success
    assert_select 'a[href=?]', repository_importance_path(@host, @repository) do
      assert_select '.badge', text: 'Critical'
      assert_select '.badge', text: 'Top 0.1%'
    end
  end

  test 'repository pages still load when the badge query fails' do
    @repository.update!(private: false)
    client = mock
    client.expects(:query).raises(ClickhouseClient::Error)
    ClickhouseClient.expects(:from_env).returns(client)
    begin
      previous_url = ENV["CLICKHOUSE_URL"]
      ENV["CLICKHOUSE_URL"] = "http://localhost"
      get host_repository_path(@host, @repository)
      assert_response :success
      assert_select 'a[title="Repository importance"] .badge', count: 0
    ensure
      ENV["CLICKHOUSE_URL"] = previous_url
    end
  end

  test 'a host list loads badges once and omits hidden repositories' do
    @repository.update!(private: false)
    @hidden_repository.update!(private: false)
    RepositoryImportance.expects(:labels).with do |ids|
      ids.sort == [@repository.id, @hidden_repository.id].sort
    end.returns(@repository.id => { critical: false, tenths: 10 }, @hidden_repository.id => { critical: true, tenths: 0 })
    get host_path(@host)
    assert_response :success
    assert_select '.repository .badge', text: 'Top 1%', count: 1
    assert_select '.repository .badge', text: 'Critical', count: 0
  end

  test 'redirects a previous name to the current name' do
    @repository.update!(full_name: 'ecosyste-ms/repositories')

    get host_repository_path(host_id: @host.name, id: 'ecosyste-ms/repos')
    assert_redirected_to host_repository_path(@host, 'ecosyste-ms/repositories')
    assert_response :moved_permanently
  end

  test 'a previous name does not hide a repository whose full_name ends in the action name' do
    renamed = create(:repository, host: @host, full_name: 'group/subgroup', owner: 'group')
    renamed.update!(full_name: 'group/moved')
    repo = create(:repository, host: @host, full_name: 'group/subgroup/releases', owner: 'group')

    get "/hosts/#{@host.name}/repositories/#{repo.full_name}"
    assert_response :success
    assert_equal repo, assigns(:repository)
  end

  test 'redirects a member route for a previous name to the current name' do
    @repository.update!(full_name: 'ecosyste-ms/repositories')

    get releases_host_repository_path(host_id: @host.name, id: 'ecosyste-ms/repos')
    assert_redirected_to releases_host_repository_path(@host, 'ecosyste-ms/repositories')
  end

  test 'shadowed member route falls back to show when full_name ends in the action name' do
    %w[dependencies readme releases scorecard].each do |suffix|
      repo = create(:repository, host: @host, full_name: "group/subgroup/#{suffix}", owner: 'group')

      get "/hosts/#{@host.name}/repositories/#{repo.full_name}"
      assert_response :success, "expected show fallback for #{suffix}"
      assert_template 'repositories/show'
      assert_equal repo, assigns(:repository)
    end
  end

  test 'shadowed member route still 404s when neither repo exists' do
    get "/hosts/#{@host.name}/repositories/nope/nada/releases"
    assert_response :not_found
  end

  test 'get a repository with hidden owner returns 404' do
    get host_repository_path(host_id: @host.name, id: @hidden_repository.full_name)
    assert_response :not_found
  end

  test 'get dependencies for repository with hidden owner returns 404' do
    get dependencies_host_repository_path(host_id: @host.name, id: @hidden_repository.full_name)
    assert_response :not_found
  end

  test 'get readme for repository with hidden owner returns 404' do
    get readme_host_repository_path(host_id: @host.name, id: @hidden_repository.full_name)
    assert_response :not_found
  end

  test 'get releases for a repository' do
    get releases_host_repository_path(host_id: @host.name, id: @repository.full_name)
    assert_response :success
    assert_template 'repositories/releases', file: 'repositories/releases.html.erb'
  end

  test 'get releases for repository with hidden owner returns 404' do
    get releases_host_repository_path(host_id: @host.name, id: @hidden_repository.full_name)
    assert_response :not_found
  end

  test 'get releases with semver sorting' do
    release1 = create(:release, repository: @repository, tag_name: 'v1.0.0', published_at: 1.day.ago)
    release2 = create(:release, repository: @repository, tag_name: 'v2.0.0', published_at: 2.days.ago)
    release3 = create(:release, repository: @repository, tag_name: 'v1.5.0', published_at: 3.days.ago)

    get releases_host_repository_path(host_id: @host.name, id: @repository.full_name, sort: 'semver')
    assert_response :success
    assert_equal [release2, release3, release1], assigns(:releases)
  end

  test 'releases with Markdown body content are rendered properly' do
    markdown_body = <<~MARKDOWN
      ### Package status

      | Package | Guide |
      | --- | --- |
      | ~~old-name~~ | https://example.org/guide |

      - [x] **Published**

      First line
      second line

      Shipped :tada:

      <script>alert(1)</script>

      ```ruby
      puts "ready"
      ```
    MARKDOWN
    create(:release, repository: @repository, tag_name: 'v1.0.0', body: markdown_body, published_at: Time.now)

    get releases_host_repository_path(host_id: @host.name, id: @repository.full_name)
    assert_response :success
    assert_select '.release-body' do
      assert_select 'h3#package-status', text: 'Package status' do
        assert_select 'a[href="#package-status"]'
      end
      assert_select 'ul li strong', text: 'Published'
      assert_select 'table td del', text: 'old-name'
      assert_select 'table td a[href="https://example.org/guide"]', text: 'https://example.org/guide'
      assert_select 'li input[type="checkbox"][checked]'
      assert_select 'p', text: /First line/ do
        assert_select 'br'
      end
      assert_select 'pre[lang="ruby"] code span'
      assert_select 'p', text: "Shipped \u{1F389}"
      assert_select 'script', count: 0
    end
  end

  test 'get releases with prefix filter' do
    v4_release = create(:release, repository: @repository, tag_name: 'v4.1.0', published_at: 1.day.ago)
    v3_release = create(:release, repository: @repository, tag_name: 'v3.2.0', published_at: 2.days.ago)
    ipfs_release = create(:release, repository: @repository, tag_name: 'ipfs-http-1.0.0', published_at: 3.days.ago)
    other_release = create(:release, repository: @repository, tag_name: 'other-1.0.0', published_at: 4.days.ago)

    get releases_host_repository_path(host_id: @host.name, id: @repository.full_name, prefix: 'v4')
    assert_response :success
    assert_includes assigns(:releases), v4_release
    assert_not_includes assigns(:releases), v3_release
    assert_not_includes assigns(:releases), ipfs_release
    assert_not_includes assigns(:releases), other_release
  end

  test 'get releases with ipfs prefix filter' do
    v4_release = create(:release, repository: @repository, tag_name: 'v4.1.0', published_at: 1.day.ago)
    ipfs_release1 = create(:release, repository: @repository, tag_name: 'ipfs-http-1.0.0', published_at: 2.days.ago)
    ipfs_release2 = create(:release, repository: @repository, tag_name: 'ipfs-http-2.0.0', published_at: 3.days.ago)
    other_release = create(:release, repository: @repository, tag_name: 'other-1.0.0', published_at: 4.days.ago)

    get releases_host_repository_path(host_id: @host.name, id: @repository.full_name, prefix: 'ipfs-http-')
    assert_response :success
    assert_not_includes assigns(:releases), v4_release
    assert_includes assigns(:releases), ipfs_release1
    assert_includes assigns(:releases), ipfs_release2
    assert_not_includes assigns(:releases), other_release
  end

  test 'get releases with prefix filter and semver sorting' do
    v4_release1 = create(:release, repository: @repository, tag_name: 'v4.1.0', published_at: 1.day.ago)
    v4_release2 = create(:release, repository: @repository, tag_name: 'v4.2.0', published_at: 2.days.ago)
    v3_release = create(:release, repository: @repository, tag_name: 'v3.2.0', published_at: 3.days.ago)

    get releases_host_repository_path(host_id: @host.name, id: @repository.full_name, prefix: 'v4', sort: 'semver')
    assert_response :success
    assert_includes assigns(:releases), v4_release1
    assert_includes assigns(:releases), v4_release2
    assert_not_includes assigns(:releases), v3_release
    assert_equal [v4_release2, v4_release1], assigns(:releases)
  end

  test 'prefix filter is case insensitive' do
    v4_release = create(:release, repository: @repository, tag_name: 'V4.1.0', published_at: 1.day.ago)
    other_release = create(:release, repository: @repository, tag_name: 'other-1.0.0', published_at: 2.days.ago)

    get releases_host_repository_path(host_id: @host.name, id: @repository.full_name, prefix: 'v4')
    assert_response :success
    assert_includes assigns(:releases), v4_release
    assert_not_includes assigns(:releases), other_release
  end

  test 'get scorecard for a repository' do
    scorecard = create(:scorecard, repository: @repository)
    get scorecard_host_repository_path(host_id: @host.name, id: @repository.full_name)
    assert_response :success
    assert_template 'repositories/scorecard', file: 'repositories/scorecard.html.erb'
    assert_equal scorecard, assigns(:scorecard)
  end

  test 'get scorecard for repository without scorecard' do
    get scorecard_host_repository_path(host_id: @host.name, id: @repository.full_name)
    assert_response :success
    assert_template 'repositories/scorecard', file: 'repositories/scorecard.html.erb'
    assert_nil assigns(:scorecard)
  end

  test 'get scorecard for repository with hidden owner returns 404' do
    get scorecard_host_repository_path(host_id: @host.name, id: @hidden_repository.full_name)
    assert_response :not_found
  end

  test 'scorecard tab appears in navigation when scorecard exists' do
    create(:scorecard, repository: @repository)
    get host_repository_path(host_id: @host.name, id: @repository.full_name)
    assert_response :success
    assert_match /href="[^"]*scorecard[^"]*">Scorecard<\/a>/, response.body
  end

  test 'scorecard tab does not appear in navigation when no scorecard exists' do
    get host_repository_path(host_id: @host.name, id: @repository.full_name)
    assert_response :success
    assert_no_match /href="[^"]*scorecard[^"]*">Scorecard<\/a>/, response.body
  end

  test 'get scorecard with no checks data does not crash' do
    scorecard = create(:scorecard, repository: @repository, data: { 'score' => 5.0, 'checks' => [] })
    get scorecard_host_repository_path(host_id: @host.name, id: @repository.full_name)
    assert_response :success
    assert_template 'repositories/scorecard', file: 'repositories/scorecard.html.erb'
    assert_equal scorecard, assigns(:scorecard)
  end

  test 'get a repository with blocked topic returns 404' do
    blocked_repo = create(:repository, host: @host, full_name: 'test/blocked-repo', owner: @owner.login, topics: ['malwarebytes-unlocked-version'])
    ENV['BLOCKED_TOPICS'] = 'malwarebytes-unlocked-version,premiere-crack-2023'
    get host_repository_path(host_id: @host.name, id: blocked_repo.full_name)
    assert_response :not_found
    ENV.delete('BLOCKED_TOPICS')
  end

  test 'get dependencies for repository with blocked topic returns 404' do
    blocked_repo = create(:repository, host: @host, full_name: 'test/blocked-repo', owner: @owner.login, topics: ['premiere-crack-2023'])
    ENV['BLOCKED_TOPICS'] = 'malwarebytes-unlocked-version,premiere-crack-2023'
    get dependencies_host_repository_path(host_id: @host.name, id: blocked_repo.full_name)
    assert_response :not_found
    ENV.delete('BLOCKED_TOPICS')
  end

  test 'get readme for repository with blocked topic returns 404' do
    blocked_repo = create(:repository, host: @host, full_name: 'test/blocked-repo', owner: @owner.login, topics: ['download-free-dxo-photolab'])
    ENV['BLOCKED_TOPICS'] = 'download-free-dxo-photolab'
    get readme_host_repository_path(host_id: @host.name, id: blocked_repo.full_name)
    assert_response :not_found
    ENV.delete('BLOCKED_TOPICS')
  end

  test 'get releases for repository with blocked topic returns 404' do
    blocked_repo = create(:repository, host: @host, full_name: 'test/blocked-repo', owner: @owner.login, topics: ['malwarebytes-unlocked-version'])
    ENV['BLOCKED_TOPICS'] = 'malwarebytes-unlocked-version'
    get releases_host_repository_path(host_id: @host.name, id: blocked_repo.full_name)
    assert_response :not_found
    ENV.delete('BLOCKED_TOPICS')
  end

  test 'releases page handles empty releases gracefully' do
    # Test when repository has no releases
    get releases_host_repository_path(host_id: @host.name, id: @repository.full_name)
    assert_response :success
    assert_not_nil assigns(:releases)
    assert_empty assigns(:releases)
  end

  test 'get scorecard for repository with blocked topic returns 404' do
    blocked_repo = create(:repository, host: @host, full_name: 'test/blocked-repo', owner: @owner.login, topics: ['premiere-crack-2023'])
    ENV['BLOCKED_TOPICS'] = 'premiere-crack-2023'
    get scorecard_host_repository_path(host_id: @host.name, id: blocked_repo.full_name)
    assert_response :not_found
    ENV.delete('BLOCKED_TOPICS')
  end
end
