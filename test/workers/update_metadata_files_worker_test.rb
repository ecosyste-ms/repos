require 'test_helper'

class UpdateMetadataFilesWorkerTest < ActiveSupport::TestCase
  test 'persists accessibility file metadata from the GitHub tree' do
    repository = create(:github_repository, default_branch: 'main', metadata: {})
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil)

    request = stub_request(:get, "https://api.github.com/repos/#{repository.full_name}/git/trees/main")
      .with(query: { recursive: 'true' })
      .to_return(status: 200, headers: { 'Content-Type' => 'application/json' }, body: {
        sha: 'abc123',
        truncated: false,
        tree: [
          { path: 'LICENSE', type: 'tree', mode: '040000', sha: 'abc123' },
          { path: 'CHANGELOG', type: 'commit', mode: '160000', sha: 'abc456' },
          { path: '.github', type: 'tree', mode: '040000', sha: 'def456' },
          { path: '.github/ACCESSIBILITY.md', type: 'blob', mode: '100644', sha: 'fed321' },
          { path: 'README.md', type: 'blob', mode: '100644', sha: 'cba654' }
        ]
      }.to_json)

    UpdateMetadataFilesWorker.new.perform(repository.id)

    assert_requested request
    assert_equal '.github/ACCESSIBILITY.md', repository.reload.metadata['files']['accessibility']
    assert_equal 'README.md', repository.metadata['files']['readme']
    assert_nil repository.metadata['files']['license']
    assert_nil repository.metadata['files']['changelog']

    repository.update!(metadata: { 'files' => repository.metadata['files'] })
    PackagePings.expects(:enqueue).never
    UpdateMetadataFilesWorker.new.perform(repository.id)
    assert_equal false, repository.reload.metadata['has_gitattributes']
  end

  test 'missing files and new attributes require the tree but superseded jobs do not' do
    repository = create(:github_repository, default_branch: 'main', pushed_at: 1.day.ago,
                        metadata: { has_gitattributes: false, gitattributes_checked_at: Time.current.iso8601, files: { readme: 'README.md' } })
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil)
    request = stub_request(:get, "https://api.github.com/repos/#{repository.full_name}/git/trees/main?recursive=true")
      .to_return(headers: { 'Content-Type' => 'application/json' },
                 body: { truncated: false, tree: [{ type: 'blob', path: 'README.md' }] }.to_json)
    worker = UpdateMetadataFilesWorker.new
    push = repository.pushed_at.iso8601(6)
    worker.perform(repository.id, ['LICENSE'], push)
    worker.perform(repository.id, %w[README.md docs/.gitattributes], push)
    worker.perform(repository.id, ['README.md'], 2.days.ago.iso8601(6))

    assert_requested request, times: 2
    assert_equal 'README.md', repository.reload.metadata.dig('files', 'readme')
  end

  test 'a newer push during a tree lookup keeps its pending metadata refresh' do
    repo = create(:github_repository, default_branch: 'main', pushed_at: 1.day.ago)
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil)
    push = Time.current
    stub_request(:get, "https://api.github.com/repos/#{repo.full_name}/git/trees/main?recursive=true")
      .to_return do
        repo.update_columns(pushed_at: push, metadata: { 'pending_metadata_push' => push.iso8601(6) })
        { headers: { 'Content-Type' => 'application/json' },
          body: { truncated: false, tree: [{ type: 'blob', path: 'old.md' }] }.to_json }
      end

    UpdateMetadataFilesWorker.new.perform(repo.id, nil, repo.pushed_at.iso8601(6))

    assert_equal push.iso8601(6), repo.reload.metadata['pending_metadata_push']
    refute repo.metadata.key?('files')
  end

  test 'a truncated tree without blobs invalidates the previous check and keeps known files' do
    repo = create(:github_repository, default_branch: 'main', metadata: {
      has_gitattributes: false, gitattributes_checked_at: Time.current.iso8601, files: { readme: 'README.md' }
    })
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil)
    stub_request(:get, "https://api.github.com/repos/#{repo.full_name}/git/trees/main?recursive=true")
      .to_return(headers: { 'Content-Type' => 'application/json' }, body: { truncated: true, tree: [] }.to_json)

    UpdateMetadataFilesWorker.new.perform(repo.id)

    assert_equal({ 'files' => { 'readme' => 'README.md' } }, repo.reload.metadata)
  end

  test 'a truncated tree cannot confirm absence of attributes' do
    repository = create(:github_repository, default_branch: 'main', metadata: { has_gitattributes: false })
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns(nil)
    stub_request(:get, "https://api.github.com/repos/#{repository.full_name}/git/trees/main?recursive=true")
      .to_return(headers: { 'Content-Type' => 'application/json' },
                 body: { truncated: true, tree: [{ type: 'blob', path: 'README.md' }] }.to_json)

    UpdateMetadataFilesWorker.new.perform(repository.id)

    refute repository.reload.metadata.key?('has_gitattributes')
  end

  test 'a missing tree keeps existing metadata on a branch with a slash' do
    files = { 'readme' => 'README.md' }
    repository = create(:github_repository, default_branch: 'release/main', metadata: { 'files' => files })
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns('test-token')
    request = stub_request(:get, "https://api.github.com/repos/#{repository.full_name}/git/trees/release/main")
      .with(query: { recursive: 'true' }, headers: { 'Authorization' => 'token test-token' })
      .to_return(status: 404, headers: { 'Content-Type' => 'application/json' }, body: '{"message":"Not Found"}')

    UpdateMetadataFilesWorker.new.perform(repository.id)

    assert_requested request, times: 1
    assert_equal files, repository.reload.metadata['files']
  end
end
