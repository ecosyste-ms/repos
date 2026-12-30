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
