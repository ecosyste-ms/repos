require 'test_helper'

class ApiV1ManifestsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @host = Host.create(name: 'GitHub', url: 'https://github.com', kind: 'github')
    @repository = @host.repositories.create(full_name: 'ecosyste-ms/repos', created_at: Time.now, updated_at: Time.now)
    @manifest = @repository.manifests.create(filepath: 'package.json')
  end

  test 'list manifests for a repository' do
    get api_v1_host_repository_manifests_path(host_id: @host.name, repository_id: @repository.full_name)
    assert_response :success
    assert_template 'manifests/index', file: 'repositories/manifests.json.jbuilder'
    
    actual_response = JSON.parse(@response.body)

    assert_equal actual_response.length, 1
    assert_equal [], actual_response.first['dependencies']
  end

  test 'manifest dependencies preserve cleaned names, false and null fields' do
    dep = create(:dependency, repository: @repository, manifest: @manifest, package_name: " @scope/pkg\n",
                 requirements: '^2.0.0', kind: 'runtime', direct: false, optional: nil)

    get api_v1_host_repository_manifests_path(@host, @repository)
    assert_response :success

    assert_equal({
      'id' => dep.id, 'package_name' => '@scope/pkg', 'ecosystem' => 'npm',
      'requirements' => '^2.0.0', 'direct' => false, 'kind' => 'runtime', 'optional' => nil
    }, response.parsed_body.sole['dependencies'].sole)
  end

  test 'falls back to repository show when full_name ends in manifests' do
    repo = @host.repositories.create!(full_name: 'group/subgroup/manifests', created_at: Time.now, updated_at: Time.now)

    get "/api/v1/hosts/#{@host.name}/repositories/#{repo.full_name}"
    assert_response :success

    body = JSON.parse(@response.body)
    assert_equal 'group/subgroup/manifests', body['full_name']
  end
end
