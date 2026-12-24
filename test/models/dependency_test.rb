require "test_helper"

class DependencyTest < ActiveSupport::TestCase
  context 'associations' do
    should belong_to(:repository)
    should belong_to(:manifest)
  end

  test "repository and tag imports skip embedded line feeds and keep valid neighbours" do
    repository = create(:repository)
    tag = create(:tag, repository: repository)
    names = ["  @scope/pkg\n", "bad\nname", "-", "#alias", "bad\r\nname", "a\tb"]
    dependencies = names.map { |name| { name: name, requirement: "*", type: "runtime" } }
    manifest = { ecosystem: "npm", path: "package.json", kind: "manifest", dependencies: dependencies }

    [repository, tag].each do |source|
      source.record_dependency_parsing("status" => "complete", "results" => { "manifests" => [manifest] })
      assert_equal ["@scope/pkg", "-", "#alias", "a\tb"].sort, source.manifests.sole.dependencies.pluck(:package_name).sort
    end
  end
end
