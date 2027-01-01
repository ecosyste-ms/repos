require "test_helper"

class RepositoryTest < ActiveSupport::TestCase
  test 'package pings include the repository ID and URL' do
    repo = create(:github_repository)
    ping = stub_request(:get, "#{PACKAGES_DOMAIN}/api/v1/packages/ping")
      .with(query: { repository_url: repo.html_url, repository_id: repo.id.to_s })

    PingPackagesWorker.new.perform(repo.id)

    assert_requested ping, times: 1
  end

  context 'associations' do
    should belong_to(:host)
    should have_many(:manifests)
    should have_many(:tags)
    should have_many(:releases)
    should have_one(:scorecard)

    should 'delete_all tags when repository is destroyed' do
      repository = create(:repository)
      tag1 = create(:tag, repository: repository)
      tag2 = create(:tag, repository: repository)
      
      assert_equal 2, repository.tags.count
      
      repository.destroy
      
      assert_equal 0, Tag.where(id: [tag1.id, tag2.id]).count
    end

    should 'delete_all releases when repository is destroyed' do
      repository = create(:repository)
      release1 = create(:release, repository: repository)
      release2 = create(:release, repository: repository)
      
      assert_equal 2, repository.releases.count
      
      repository.destroy
      
      assert_equal 0, Release.where(id: [release1.id, release2.id]).count
    end

    should 'delete tag manifests and their dependencies when repository is destroyed' do
      repository = create(:repository)
      tag = create(:tag, repository: repository)
      tag_manifest = create(:manifest, repository: nil, tag: tag)
      tag_dependency = create(:dependency, repository: repository, manifest: tag_manifest)
      legacy_dependency = create(:dependency, repository: create(:repository), manifest: tag_manifest)
      repository_manifest = create(:manifest, repository: repository)
      repository_dependency = create(:dependency, repository: repository, manifest: repository_manifest)

      other_tag = create(:tag)
      other_manifest = create(:manifest, repository: nil, tag: other_tag)
      other_dependency = create(:dependency, repository: other_tag.repository, manifest: other_manifest)

      repository.destroy

      assert_not Manifest.exists?(tag_manifest.id)
      assert_not Dependency.exists?(tag_dependency.id)
      assert_not Dependency.exists?(legacy_dependency.id)
      assert_not Manifest.exists?(repository_manifest.id)
      assert_not Dependency.exists?(repository_dependency.id)
      assert Manifest.exists?(other_manifest.id)
      assert Dependency.exists?(other_dependency.id)
    end

    should 'delete tag manifests when destroyed without a statement timeout' do
      repository = create(:repository)
      tag_manifest = create(:manifest, repository: nil, tag: create(:tag, repository: repository))
      tag_dependency = create(:dependency, repository: repository, manifest: tag_manifest)

      repository.destroy_without_statement_timeout!

      assert_not Manifest.exists?(tag_manifest.id)
      assert_not Dependency.exists?(tag_dependency.id)
    end
  end

  context 'purl method' do
    setup do
      @host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
      @repository = Repository.create!(
        full_name: 'rails/rails',
        owner: 'rails',
        uuid: '123',
        host: @host,
        created_at: Time.now,
        updated_at: Time.now
      )
    end

    should 'generate correct purl for github repository' do
      expected_purl = "pkg:github/rails/rails"
      assert_equal expected_purl, @repository.purl
    end
  end

  context 'sbom method' do
    should 'split maven group and artifact into namespace and name' do
      repository = create(:repository)
      manifest = create(:manifest, :maven, repository: repository)
      create(:dependency, repository: repository, manifest: manifest,
             ecosystem: 'maven', package_name: 'org.hamcrest:hamcrest', requirements: '2.2')

      component = repository.sbom[:components].find { |c| c[:name] == 'org.hamcrest:hamcrest' }

      assert_equal 'pkg:maven/org.hamcrest/hamcrest', component[:purl]
    end

    should 'percent-encode the npm scope and omit the version range for manifest dependencies' do
      repository = create(:repository)
      manifest = create(:manifest, :npm, repository: repository)
      create(:dependency, repository: repository, manifest: manifest,
             ecosystem: 'npm', package_name: '@babel/core', requirements: '^7.19.6')

      component = repository.sbom[:components].find { |c| c[:name] == '@babel/core' }

      assert_equal 'pkg:npm/%40babel/core', component[:purl]
      assert_nil component[:version]
      assert_not_includes component.keys, :version
    end

    should 'include the exact version in the version field and purl for lockfile dependencies' do
      repository = create(:repository)
      manifest = create(:manifest, :npm_lockfile, repository: repository)
      create(:dependency, repository: repository, manifest: manifest,
             ecosystem: 'npm', package_name: '@babel/core', requirements: '7.19.6')
      create(:dependency, repository: repository, manifest: manifest,
             ecosystem: 'maven', package_name: 'org.hamcrest:hamcrest', requirements: '2.2')
      create(:dependency, repository: repository, manifest: manifest,
             ecosystem: 'go', package_name: 'github.com/gorilla/mux', requirements: 'v1.8.0')

      components = repository.sbom[:components].index_by { |c| c[:name] }

      assert_equal '7.19.6', components['@babel/core'][:version]
      assert_equal 'pkg:npm/%40babel/core@7.19.6', components['@babel/core'][:purl]
      assert_equal '2.2', components['org.hamcrest:hamcrest'][:version]
      assert_equal 'pkg:maven/org.hamcrest/hamcrest@2.2', components['org.hamcrest:hamcrest'][:purl]
      assert_equal 'v1.8.0', components['github.com/gorilla/mux'][:version]
      assert_equal 'pkg:golang/github.com/gorilla/mux@v1.8.0', components['github.com/gorilla/mux'][:purl]
    end

    should 'split docker image names into namespace and name' do
      repository = create(:repository)
      manifest = create(:manifest, repository: repository, filepath: 'Dockerfile')
      create(:dependency, repository: repository, manifest: manifest,
             ecosystem: 'docker', package_name: 'library/nginx', requirements: '1.27')

      component = repository.sbom[:components].find { |c| c[:name] == 'library/nginx' }

      assert_equal 'pkg:docker/library/nginx', component[:purl]
    end

    should 'omit the purl for an ecosystem with no purl type' do
      repository = create(:repository)
      manifest = create(:manifest, repository: repository, filepath: 'Cartfile')
      create(:dependency, repository: repository, manifest: manifest,
             ecosystem: 'carthage', package_name: 'Alamofire/Alamofire', requirements: '~> 5.0')

      component = repository.sbom[:components].find { |c| c[:name] == 'Alamofire/Alamofire' }

      assert_not_nil component
      assert_not_includes component.keys, :purl
    end
  end

  context 'scorecard' do
    should 'return true for has_scorecard? when scorecard exists' do
      repository = create(:repository)
      create(:scorecard, repository: repository)
      assert repository.has_scorecard?
    end

    should 'return false for has_scorecard? when no scorecard exists' do
      repository = create(:repository)
      assert_not repository.has_scorecard?
    end
  end

  context 'owner_hidden? method' do
    setup do
      @host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
      @visible_owner = Owner.create!(login: 'visible', host: @host, hidden: false)
      @hidden_owner = Owner.create!(login: 'hidden', host: @host, hidden: true)
      @nil_owner = Owner.create!(login: 'nil-owner', host: @host, hidden: nil)
    end

    should 'return false for repository with visible owner' do
      repository = Repository.create!(
        full_name: 'visible/repo',
        owner: 'visible',
        uuid: '123',
        host: @host,
        created_at: Time.now,
        updated_at: Time.now
      )
      assert_equal false, repository.owner_hidden?
    end

    should 'return true for repository with hidden owner' do
      repository = Repository.create!(
        full_name: 'hidden/repo',
        owner: 'hidden',
        uuid: '123',
        host: @host,
        created_at: Time.now,
        updated_at: Time.now
      )
      assert_equal true, repository.owner_hidden?
    end

    should 'return false for repository with nil hidden owner' do
      repository = Repository.create!(
        full_name: 'nil-owner/repo',
        owner: 'nil-owner',
        uuid: '123',
        host: @host,
        created_at: Time.now,
        updated_at: Time.now
      )
      assert_equal false, repository.owner_hidden?
    end

    should 'return false for repository with no owner' do
      repository = Repository.create!(
        full_name: 'no/owner',
        owner: '',
        uuid: '123',
        host: @host,
        created_at: Time.now,
        updated_at: Time.now
      )
      assert_equal false, repository.owner_hidden?
    end

    should 'return false for repository with nonexistent owner' do
      repository = Repository.create!(
        full_name: 'nonexistent/repo',
        owner: 'nonexistent',
        uuid: '123',
        host: @host,
        created_at: Time.now,
        updated_at: Time.now
      )
      assert_equal false, repository.owner_hidden?
    end
  end

  context 'destroy_without_statement_timeout! method' do
    should 'destroy the repository with the statement timeout lifted' do
      repository = create(:repository)
      create(:tag, repository: repository)
      timeouts = []
      repository.singleton_class.prepend(Module.new do
        define_method(:destroy!) do
          timeouts << self.class.connection.select_value('SHOW statement_timeout')
          super()
        end
      end)

      repository.destroy_without_statement_timeout!

      assert_equal ['0'], timeouts
      assert_nil Repository.find_by(id: repository.id)
      assert_equal 0, Tag.where(repository_id: repository.id).count
    end
  end

  context 'link_releases_to_tags method' do
    setup do
      @repository = create(:repository)
    end

    should 'link releases to tags with the same name' do
      tag = create(:tag, repository: @repository, name: 'v1.0.0')
      other_tag = create(:tag, repository: @repository, name: 'v2.0.0')
      release = create(:release, repository: @repository, tag_name: 'v1.0.0')
      other_release = create(:release, repository: @repository, tag_name: 'v2.0.0')

      assert_equal 2, @repository.link_releases_to_tags
      assert_equal tag, release.reload.tag
      assert_equal other_tag, other_release.reload.tag
      assert_equal release, tag.reload.release
    end

    should 'not link releases to tags of another repository' do
      create(:tag, name: 'v1.0.0')
      release = create(:release, repository: @repository, tag_name: 'v1.0.0')

      assert_equal 0, @repository.link_releases_to_tags
      assert_nil release.reload.tag_id
    end

    should 'skip releases that are already linked' do
      tag = create(:tag, repository: @repository, name: 'v1.0.0')
      create(:release, repository: @repository, tag_name: 'v1.0.0')
      @repository.link_releases_to_tags

      assert_no_changes -> { tag.reload.updated_at } do
        assert_equal 0, @repository.link_releases_to_tags
      end
    end

    should 'link a release when its tag arrives later' do
      release = create(:release, repository: @repository, tag_name: 'v1.0.0')
      assert_equal 0, @repository.link_releases_to_tags

      tag = create(:tag, repository: @repository, name: 'v1.0.0')
      assert_equal 1, @repository.link_releases_to_tags
      assert_equal tag.id, release.reload.tag_id
    end

    should 'only link the given tag names' do
      tag = create(:tag, repository: @repository, name: 'v1.0.0')
      create(:tag, repository: @repository, name: 'v2.0.0')
      release = create(:release, repository: @repository, tag_name: 'v1.0.0')
      other_release = create(:release, repository: @repository, tag_name: 'v2.0.0')

      assert_equal 1, @repository.link_releases_to_tags(tag_names: ['v1.0.0'])
      assert_equal tag.id, release.reload.tag_id
      assert_nil other_release.reload.tag_id
    end

    should 'touch linked tags and releases' do
      tag = create(:tag, repository: @repository, name: 'v1.0.0', updated_at: 1.day.ago)
      release = create(:release, repository: @repository, tag_name: 'v1.0.0', updated_at: 1.day.ago)

      @repository.link_releases_to_tags

      assert_operator tag.reload.updated_at, :>, 1.hour.ago
      assert_operator release.reload.updated_at, :>, 1.hour.ago
    end
  end

  context 'sync method' do
    should 'return early if host is nil' do
      repository = Repository.new(
        full_name: 'test/repo',
        owner: 'test',
        uuid: '456',
        host: nil,
        created_at: Time.now,
        updated_at: Time.now
      )
      
      assert_nil repository.sync
    end
  end

  context 'sync_scorecard method' do
    should 'call Scorecard.lookup with self when enabled' do
      ENV['SCORECARD_SYNC_ENABLED'] = 'true'
      host = create(:host)
      repository = create(:repository, host: host)

      stub_request(:get, "https://api.scorecard.dev/projects/#{repository.html_url.gsub(%r{http(s)?://}, '')}")
        .to_return(status: 200, body: { score: 8.0, repo: { name: repository.full_name } }.to_json)

      scorecard = repository.sync_scorecard

      assert_not_nil scorecard
      assert_equal repository, scorecard.repository
      assert_equal 8.0, scorecard.score
    ensure
      ENV.delete('SCORECARD_SYNC_ENABLED')
    end

    should 'do nothing when not enabled' do
      ENV.delete('SCORECARD_SYNC_ENABLED')
      host = create(:host)
      repository = create(:repository, host: host)

      Scorecard.expects(:lookup).never

      assert_nil repository.sync_scorecard
    end
  end

  context 'sync_scorecard_async method' do
    should 'call SyncScorecardWorker.perform_async when enabled' do
      ENV['SCORECARD_SYNC_ENABLED'] = 'true'
      host = create(:host)
      repository = create(:repository, host: host)

      SyncScorecardWorker.expects(:perform_async).with(repository.id).once

      repository.sync_scorecard_async
    ensure
      ENV.delete('SCORECARD_SYNC_ENABLED')
    end

    should 'not enqueue worker when not enabled' do
      ENV.delete('SCORECARD_SYNC_ENABLED')
      host = create(:host)
      repository = create(:repository, host: host)

      SyncScorecardWorker.expects(:perform_async).never

      repository.sync_scorecard_async
    end
  end

  context 'has_scorecard scope' do
    should 'return repositories with scorecards' do
      host = create(:host)
      repo_with_scorecard = create(:repository, host: host)
      repo_without_scorecard = create(:repository, host: host)
      create(:scorecard, repository: repo_with_scorecard)
      
      repositories_with_scorecards = Repository.has_scorecard
      
      assert_includes repositories_with_scorecards, repo_with_scorecard
      assert_not_includes repositories_with_scorecards, repo_without_scorecard
    end
  end

  context 'fetch_metadata_files_list method' do
    setup do
      @host = create(:host)
      @repository = create(:repository, host: @host)
    end

    should 'return nil when file list is blank' do
      @repository.stubs(:get_file_list).returns(nil)
      assert_nil @repository.fetch_metadata_files_list
      
      @repository.stubs(:get_file_list).returns([])
      assert_nil @repository.fetch_metadata_files_list
    end

    should 'find readme files in various locations' do
      file_list = [
        'README.md',
        'docs/README.txt',
        '.github/README.rst',
        '.gitlab/README',
        'readme.markdown',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'README.md', result[:readme]
    end

    should 'prefer a root canonical README regardless of file ordering' do
      paths = ['README-ja.md', 'README-ko.md', 'docs/README.md', '.github/README.md', 'README.md', 'README.txt']
      [paths, paths.reverse, paths.rotate(2)].each do |files|
        @repository.stubs(:get_file_list).returns(files)
        assert_equal 'README.md', @repository.fetch_metadata_files_list[:readme]
      end
    end

    should 'recognize mixed case canonical names and fall back to translated files' do
      @repository.stubs(:get_file_list).returns(['README-ja.md', 'ReadMe.rst'])
      assert_equal 'ReadMe.rst', @repository.fetch_metadata_files_list[:readme]
      @repository.stubs(:get_file_list).returns(['README-ko.md', 'README-ja.md'])
      assert_equal 'README-ja.md', @repository.fetch_metadata_files_list[:readme]
      @repository.stubs(:get_file_list).returns(['README-images/banner.png', 'docs/README.md'])
      assert_equal 'docs/README.md', @repository.fetch_metadata_files_list[:readme]
    end

    should 'find changelog files' do
      file_list = [
        'CHANGELOG.md',
        'HISTORY.txt',
        'NEWS.rst',
        'changes.md',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'CHANGELOG.md', result[:changelog]
    end

    should 'find contributing files in various locations' do
      file_list = [
        'CONTRIBUTING.md',
        'docs/CONTRIBUTING.txt',
        '.github/CONTRIBUTING.rst',
        '.gitlab/CONTRIBUTING',
        'contributing.markdown',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'CONTRIBUTING.md', result[:contributing]
    end

    should 'find accessibility files in each supported location regardless of case' do
      ['ACCESSIBILITY.md', 'docs/ACCESSIBILITY.md', '.github/ACCESSIBILITY.md', '.gitlab/ACCESSIBILITY.md', 'accessibility.md'].each do |path|
        @repository.stubs(:get_file_list).returns(['src/ACCESSIBILITY.md', path, 'README.md'])

        assert_equal path, @repository.fetch_metadata_files_list[:accessibility]
      end
    end

    should 'ignore accessibility files outside supported locations' do
      @repository.stubs(:get_file_list).returns(['src/ACCESSIBILITY.md'])

      assert_nil @repository.fetch_metadata_files_list[:accessibility]
    end

    should 'find funding files' do
      file_list = [
        'FUNDING.yml',
        '.github/FUNDING.yaml',
        'docs/FUNDING.yml',
        '.gitlab/FUNDING.yaml',
        'funding.txt',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)

      result = @repository.fetch_metadata_files_list
      assert_equal 'FUNDING.yml', result[:funding]
    end

    should 'find funding.json files' do
      file_list = [
        'FUNDING.json',
        '.github/FUNDING.json',
        'docs/FUNDING.json',
        '.gitlab/FUNDING.json',
        'funding.txt',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)

      result = @repository.fetch_metadata_files_list
      assert_equal 'FUNDING.json', result[:funding]
    end

    should 'find license files' do
      file_list = [
        'LICENSE',
        'COPYING',
        'MIT-LICENSE',
        'license.txt',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'LICENSE', result[:license]
    end

    should 'find code of conduct files' do
      file_list = [
        'CODE_OF_CONDUCT.md',
        'CODE-OF-CONDUCT.txt',
        '.github/CODE_OF_CONDUCT.rst',
        'docs/CODE-OF-CONDUCT',
        '.gitlab/CODE_OF_CONDUCT.md',
        'code_of_conduct.lowercase',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'CODE_OF_CONDUCT.md', result[:code_of_conduct]
    end

    should 'find threat model files' do
      file_list = [
        'THREAT_MODEL.md',
        'THREAT-MODEL.txt',
        'threat_model.lowercase',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'THREAT_MODEL.md', result[:threat_model]
    end

    should 'find audit files' do
      file_list = [
        'AUDIT.md',
        'audit.txt',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'AUDIT.md', result[:audit]
    end

    should 'find citation files' do
      file_list = [
        'CITATION.cff',
        'citation.md',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'CITATION.cff', result[:citation]
    end

    should 'find codeowners files in various locations' do
      file_list = [
        'CODEOWNERS',
        '.github/CODEOWNERS',
        'docs/CODEOWNERS',
        '.gitlab/CODEOWNERS',
        'codeowners.txt',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'CODEOWNERS', result[:codeowners]
    end

    should 'find security files in various locations' do
      file_list = [
        'SECURITY.md',
        '.github/SECURITY.txt',
        'docs/SECURITY.rst',
        '.gitlab/SECURITY',
        'security.lowercase',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'SECURITY.md', result[:security]
    end

    should 'find support files in various locations' do
      file_list = [
        'SUPPORT.md',
        '.github/SUPPORT.txt',
        'docs/SUPPORT.rst',
        '.gitlab/SUPPORT',
        'support.lowercase',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'SUPPORT.md', result[:support]
    end

    should 'find governance files in various locations' do
      file_list = [
        'GOVERNANCE.md',
        '.github/GOVERNANCE.txt',
        'docs/GOVERNANCE.rst',
        '.gitlab/GOVERNANCE',
        'governance.lowercase',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'GOVERNANCE.md', result[:governance]
    end

    should 'find roadmap files in various locations' do
      file_list = [
        'ROADMAP.md',
        '.github/ROADMAP.txt',
        'docs/ROADMAP.rst',
        '.gitlab/ROADMAP',
        'roadmap.lowercase',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'ROADMAP.md', result[:roadmap]
    end

    should 'find authors files' do
      file_list = [
        'AUTHORS',
        'AUTHORS.md',
        'authors.txt',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'AUTHORS', result[:authors]
    end

    should 'find dei files in various locations' do
      file_list = [
        'DEI.md',
        '.github/DEI.txt',
        'docs/DEI.rst',
        '.gitlab/DEI',
        'dei.lowercase',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'DEI.md', result[:dei]
    end

    should 'find publiccode files' do
      file_list = [
        'publiccode.yml',
        'publiccode.yaml',
        'publiccode.txt',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'publiccode.yml', result[:publiccode]
    end

    should 'find codemeta files' do
      file_list = [
        'codemeta.json',
        'codemeta.txt',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'codemeta.json', result[:codemeta]
    end

    should 'find zenodo files' do
      file_list = [
        '.zenodo.json',
        'zenodo.json',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal '.zenodo.json', result[:zenodo]
    end

    should 'find notice files with various extensions' do
      file_list = [
        'NOTICE',
        'NOTICE.md',
        'NOTICE.txt',
        '.github/NOTICE',
        'docs/NOTICE.md',
        '.gitlab/NOTICE.txt',
        'notice.lowercase',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'NOTICE', result[:notice]
    end

    should 'find maintainers files with various extensions' do
      file_list = [
        'MAINTAINERS',
        'MAINTAINERS.md',
        'MAINTAINERS.txt',
        '.github/MAINTAINERS',
        'docs/MAINTAINERS.md',
        '.gitlab/MAINTAINERS.txt',
        'maintainers.lowercase',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'MAINTAINERS', result[:maintainers]
    end

    should 'find copyright files with various extensions' do
      file_list = [
        'COPYRIGHT',
        'COPYRIGHT.md',
        'COPYRIGHT.txt',
        'copyright.lowercase',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'COPYRIGHT', result[:copyright]
    end

    should 'find agents files' do
      file_list = [
        'AGENTS.md',
        '.github/AGENTS.md',
        'docs/AGENTS.md',
        '.gitlab/AGENTS.md',
        'agents.txt',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)

      result = @repository.fetch_metadata_files_list
      assert_equal 'AGENTS.md', result[:agents]
    end

    should 'find claude files' do
      file_list = [
        'CLAUDE.md',
        'docs/CLAUDE.md',
        'claude.txt',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)

      result = @repository.fetch_metadata_files_list
      assert_equal 'CLAUDE.md', result[:claude]
    end

    should 'find gemini files' do
      file_list = [
        'GEMINI.md',
        'docs/GEMINI.md',
        'gemini.txt',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)

      result = @repository.fetch_metadata_files_list
      assert_equal 'GEMINI.md', result[:gemini]
    end

    should 'find cursor rules files' do
      file_list = [
        'cursorrules',
        '.cursorrules',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)

      result = @repository.fetch_metadata_files_list
      assert_equal '.cursorrules', result[:cursor]
    end

    should 'find cursor rules directory entries' do
      file_list = [
        '.cursor/rules/general.mdc',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)

      result = @repository.fetch_metadata_files_list
      assert_equal '.cursor/rules/general.mdc', result[:cursor]
    end

    should 'find copilot instructions files' do
      file_list = [
        'copilot-instructions.md',
        '.github/copilot-instructions.md',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)

      result = @repository.fetch_metadata_files_list
      assert_equal '.github/copilot-instructions.md', result[:copilot]
    end

    should 'find dco files with various extensions' do
      file_list = [
        'DCO',
        'DCO.md',
        'DCO.txt',
        '.github/DCO',
        'docs/DCO.md',
        '.gitlab/DCO.txt',
        'dco.lowercase',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'DCO', result[:dco]
    end

    should 'find cla files with various names and extensions' do
      file_list = [
        'CLA',
        'CLA.md',
        'CLA.txt',
        'CONTRIBUTOR_LICENSE_AGREEMENT',
        'CONTRIBUTOR-LICENSE-AGREEMENT.md',
        'CONTRIBUTOR LICENSE AGREEMENT.txt',
        '.github/CLA.md',
        'docs/CONTRIBUTOR_LICENSE_AGREEMENT',
        '.gitlab/CONTRIBUTOR-LICENSE-AGREEMENT.txt',
        'cla.lowercase',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'CLA', result[:cla]
    end

    should 'find disclosure files' do
      file_list = [
        'DISCLOSURE',
        'DISCLOSURE.md',
        'DISCLOSURE.txt',
        'disclosure',
        'other.txt'
      ]
      @repository.stubs(:get_file_list).returns(file_list)

      result = @repository.fetch_metadata_files_list
      assert_equal 'DISCLOSURE', result[:disclosure]
    end

    should 'return hash with all keys even when no files match' do
      file_list = ['unrelated.txt', 'random.file']
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      
      assert_instance_of Hash, result
      assert_nil result[:readme]
      assert_nil result[:changelog]
      assert_nil result[:contributing]
      assert_nil result[:funding]
      assert_nil result[:license]
      assert_nil result[:code_of_conduct]
      assert_nil result[:threat_model]
      assert_nil result[:audit]
      assert_nil result[:citation]
      assert_nil result[:codeowners]
      assert_nil result[:security]
      assert_nil result[:accessibility]
      assert_nil result[:support]
      assert_nil result[:governance]
      assert_nil result[:roadmap]
      assert_nil result[:authors]
      assert_nil result[:dei]
      assert_nil result[:publiccode]
      assert_nil result[:codemeta]
      assert_nil result[:zenodo]
      assert_nil result[:notice]
      assert_nil result[:maintainers]
      assert_nil result[:copyright]
      assert_nil result[:agents]
      assert_nil result[:claude]
      assert_nil result[:gemini]
      assert_nil result[:cursor]
      assert_nil result[:copilot]
      assert_nil result[:dco]
      assert_nil result[:cla]
      assert_nil result[:disclosure]
    end

    should 'choose mixed case README filenames deterministically' do
      file_list = [
        'readme.md',
        'README.MD',
        'ReadMe.txt',
        'LICENSE.txt',
        'License',
        'LICENCE'
      ]
      @repository.stubs(:get_file_list).returns(file_list)
      
      result = @repository.fetch_metadata_files_list
      assert_equal 'README.MD', result[:readme]
      assert_equal 'LICENSE.txt', result[:license]
    end
  end

  context 'update_metadata_files method' do
    setup do
      @repository = create(:repository, metadata: {})
    end

    should 'ping packages after changed funding metadata is saved' do
      @repository.stubs(:fetch_metadata_files_list).returns(funding: '.github/FUNDING.yml')
      @repository.stubs(:related_dot_github_repo).returns(nil)
      @repository.stubs(:get_file_contents).with('.github/FUNDING.yml').returns(content: "github: example\n")
      @repository.expects(:ping_packages_async).once

      @repository.update_metadata_files

      assert_equal({ 'github' => 'example' }, @repository.reload.metadata['funding'])
    end

    should 'not ping packages when metadata is unchanged' do
      @repository.update!(metadata: { 'files' => { 'funding' => nil } })
      @repository.stubs(:fetch_metadata_files_list).returns(funding: nil)
      @repository.expects(:ping_packages_async).never

      @repository.update_metadata_files
    end
  end

  context 'transform_funding_json method' do
    setup do
      @host = create(:host)
      @repository = create(:repository, host: @host)
    end

    should 'extract URLs from funding.json channels' do
      funding_json = {
        "channels" => [
          { "id" => "1", "type" => "payment-provider", "address" => "https://patreon.com/example" },
          { "id" => "2", "type" => "payment-provider", "address" => "https://opencollective.com/example" }
        ]
      }

      result = @repository.transform_funding_json(funding_json)
      assert_equal({ "custom" => ["https://patreon.com/example", "https://opencollective.com/example"] }, result)
    end

    should 'return empty hash when channels are missing' do
      funding_json = { "entity" => { "name" => "Test" } }

      result = @repository.transform_funding_json(funding_json)
      assert_equal({}, result)
    end

    should 'return empty hash when input is not a hash' do
      result = @repository.transform_funding_json([])
      assert_equal({}, result)
    end

    should 'filter out non-URL addresses' do
      funding_json = {
        "channels" => [
          { "id" => "1", "type" => "payment-provider", "address" => "https://example.com" },
          { "id" => "2", "type" => "bank", "address" => "IBAN123456" },
          { "id" => "3", "type" => "payment-provider", "address" => "http://another.com" }
        ]
      }

      result = @repository.transform_funding_json(funding_json)
      assert_equal({ "custom" => ["https://example.com", "http://another.com"] }, result)
    end

    should 'handle channels with missing addresses' do
      funding_json = {
        "channels" => [
          { "id" => "1", "type" => "payment-provider", "address" => "https://example.com" },
          { "id" => "2", "type" => "payment-provider" }
        ]
      }

      result = @repository.transform_funding_json(funding_json)
      assert_equal({ "custom" => ["https://example.com"] }, result)
    end

    should 'return empty hash when no valid URLs found' do
      funding_json = {
        "channels" => [
          { "id" => "1", "type" => "bank", "address" => "IBAN123456" }
        ]
      }

      result = @repository.transform_funding_json(funding_json)
      assert_equal({}, result)
    end

    should 'return empty hash for drips network schema' do
      funding_json = {
        "drips" => {
          "ethereum" => {
            "ownedBy" => "0x18deEE9699526f8C8a87004b2e4e55029Fb26b9a"
          }
        }
      }

      result = @repository.transform_funding_json(funding_json)
      assert_equal({}, result)
    end

    should 'return empty hash for other unknown schemas' do
      funding_json = {
        "custom_field" => "value",
        "another_field" => { "nested" => "data" }
      }

      result = @repository.transform_funding_json(funding_json)
      assert_equal({}, result)
    end
  end

  context 'has_blocked_topic? method' do
    setup do
      @host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
    end

    should 'return false when topics are blank' do
      repository = Repository.create!(
        full_name: 'test/repo',
        owner: 'test',
        uuid: '123',
        host: @host,
        topics: nil,
        created_at: Time.now,
        updated_at: Time.now
      )
      ENV['BLOCKED_TOPICS'] = 'bad-topic'
      assert_equal false, repository.has_blocked_topic?
      ENV.delete('BLOCKED_TOPICS')
    end

    should 'return false when BLOCKED_TOPICS env var is not set' do
      repository = Repository.create!(
        full_name: 'test/repo',
        owner: 'test',
        uuid: '123',
        host: @host,
        topics: ['good-topic'],
        created_at: Time.now,
        updated_at: Time.now
      )
      ENV.delete('BLOCKED_TOPICS')
      assert_equal false, repository.has_blocked_topic?
    end

    should 'return true when repository has a blocked topic' do
      repository = Repository.create!(
        full_name: 'test/repo',
        owner: 'test',
        uuid: '123',
        host: @host,
        topics: ['good-topic', 'malwarebytes-unlocked-version', 'another-topic'],
        created_at: Time.now,
        updated_at: Time.now
      )
      ENV['BLOCKED_TOPICS'] = 'malwarebytes-unlocked-version,premiere-crack-2023'
      assert_equal true, repository.has_blocked_topic?
      ENV.delete('BLOCKED_TOPICS')
    end

    should 'return false when repository has no blocked topics' do
      repository = Repository.create!(
        full_name: 'test/repo',
        owner: 'test',
        uuid: '123',
        host: @host,
        topics: ['good-topic', 'another-good-topic'],
        created_at: Time.now,
        updated_at: Time.now
      )
      ENV['BLOCKED_TOPICS'] = 'malwarebytes-unlocked-version,premiere-crack-2023'
      assert_equal false, repository.has_blocked_topic?
      ENV.delete('BLOCKED_TOPICS')
    end

    should 'handle comma separated list with spaces' do
      repository = Repository.create!(
        full_name: 'test/repo',
        owner: 'test',
        uuid: '123',
        host: @host,
        topics: ['download-free-dxo-photolab'],
        created_at: Time.now,
        updated_at: Time.now
      )
      ENV['BLOCKED_TOPICS'] = 'malwarebytes-unlocked-version, download-free-dxo-photolab , premiere-crack-2023'
      assert_equal true, repository.has_blocked_topic?
      ENV.delete('BLOCKED_TOPICS')
    end
  end

  context 'sync methods with hidden owners' do
    setup do
      @host = FactoryBot.create(:github_host)
      @visible_owner = FactoryBot.create(:owner, host: @host, login: 'visible', hidden: false)
      @hidden_owner = FactoryBot.create(:hidden_owner, host: @host, login: 'hidden')
      @visible_repo = FactoryBot.create(:repository, host: @host, full_name: 'visible/repo', owner: 'visible')
      @hidden_repo = FactoryBot.create(:repository, host: @host, full_name: 'hidden/repo', owner: 'hidden')
    end

    should 'not sync repository with hidden owner' do
      @host.expects(:host_instance).never
      @hidden_repo.sync
    end

    should 'sync repository with visible owner' do
      @host.stubs(:host_instance).returns(mock('host_instance').tap do |m|
        m.expects(:update_from_host).with(@visible_repo).once
      end)
      @visible_repo.sync
    end

    should 'not sync_owner for repository with hidden owner' do
      @host.expects(:sync_owner).never
      @hidden_repo.sync_owner
    end

    should 'not sync_owner_async for repository with hidden owner' do
      @host.expects(:sync_owner_async).never
      @hidden_repo.sync_owner_async
    end

    should 'not sync_extra_details for repository with hidden owner' do
      @hidden_repo.expects(:parse_dependencies).never
      @hidden_repo.expects(:update_metadata_files).never
      @hidden_repo.sync_extra_details(force: true)
    end

    should 'sync_extra_details for repository with visible owner' do
      @visible_repo.update(files_changed: true, pushed_at: 1.day.ago)
      @visible_repo.expects(:parse_dependencies).at_least_once
      @visible_repo.expects(:update_metadata_files).once
      GithubTagChecks.expects(:enqueue).with(@visible_repo.id)
      @visible_repo.sync_extra_details
    end
  end

  context 'parse_dependencies method' do
    setup do
      @host = FactoryBot.create(:github_host)
      @repository = FactoryBot.create(:repository, host: @host, full_name: 'test/repo', owner: 'test')
    end

    should 'replace a missing job for a recently synced repository' do
      @repository.update_columns(dependency_job_id: 'old-job-id', last_synced_at: Time.current)

      first_response = mock('first_response')
      first_response.stubs(:status).returns(404)
      first_response.stubs(:success?).returns(false)

      second_response = mock('second_response')
      second_response.stubs(:status).returns(200)
      second_response.stubs(:success?).returns(true)
      second_response.stubs(:body).returns({ id: 'new-job-id', status: 'pending' }.to_json)

      conn = mock('connection')
      conn.expects(:get).with("/api/v1/jobs/old-job-id").returns(first_response)
      conn.expects(:post).with("/api/v1/jobs?url=#{CGI.escape(@repository.download_url)}").returns(second_response)

      @repository.stubs(:ecosystem_connection).returns(conn)

      @repository.parse_dependencies

      @repository.reload
      assert_equal 'new-job-id', @repository.dependency_job_id
    end

    should 'not clear dependency_job_id when response is not 404' do
      @repository.update_column(:dependency_job_id, 'existing-job-id')

      response = mock('response')
      response.stubs(:status).returns(500)
      response.stubs(:success?).returns(false)

      conn = mock('connection')
      conn.expects(:get).with("/api/v1/jobs/existing-job-id").returns(response)
      conn.expects(:post).never

      @repository.stubs(:ecosystem_connection).returns(conn)

      assert_raises(Faraday::ServerError) { @repository.parse_dependencies }

      @repository.reload
      assert_equal 'existing-job-id', @repository.dependency_job_id
    end

    should 'process successfully when job exists' do
      @repository.update_column(:dependency_job_id, 'existing-job-id')

      response = mock('response')
      response.stubs(:status).returns(200)
      response.stubs(:success?).returns(true)
      response.stubs(:body).returns({ id: 'existing-job-id', status: 'complete', results: { manifests: [] } }.to_json)

      conn = mock('connection')
      conn.expects(:get).with("/api/v1/jobs/existing-job-id").returns(response)

      @repository.stubs(:ecosystem_connection).returns(conn)

      @repository.parse_dependencies

      @repository.reload
      assert_nil @repository.dependency_job_id
      assert_not_nil @repository.dependencies_parsed_at
    end
  end

  context 'parse_dependencies_for_github_actions_tags method' do
    setup do
      @host = FactoryBot.create(:github_host)
      @repo = FactoryBot.create(:repository, host: @host, full_name: 'actions/checkout', owner: 'actions')
    end

    should 'process GitHub Actions package names' do
      Repository.stubs(:github_actions_package_names).returns(Set.new([
        'actions/checkout',
        'actions/setup-node',
        'actions/upload-artifact'
      ]))
      Host.stubs(:find_by_name).with("GitHub").returns(@host)

      @host.expects(:find_repository).with("actions/checkout").returns(nil)
      @host.expects(:sync_repository_async).with("actions/checkout").once
      @host.expects(:find_repository).with("actions/setup-node").returns(nil)
      @host.expects(:sync_repository_async).with("actions/setup-node").once
      @host.expects(:find_repository).with("actions/upload-artifact").returns(nil)
      @host.expects(:sync_repository_async).with("actions/upload-artifact").once

      Repository.parse_dependencies_for_github_actions_tags
    end

    should 'load GitHub Actions package names from each endpoint page' do
      first_response = mock('first_response')
      first_response.stubs(:success?).returns(true)
      first_response.stubs(:body).returns(['actions/checkout', 'actions/setup-node'].to_json)
      first_response.stubs(:headers).returns({
        "Link" => '<https://packages.ecosyste.ms/api/v1/registries/github%20actions/package_names?per_page=10000&sort=name&order=asc&page=2>; rel="next"'
      })

      second_response = mock('second_response')
      second_response.stubs(:success?).returns(true)
      second_response.stubs(:body).returns(['actions/upload-artifact'])
      second_response.stubs(:headers).returns({})

      conn = mock('connection')
      conn.expects(:get)
        .with("/api/v1/registries/github%20actions/package_names?per_page=10000&sort=name&order=asc")
        .returns(first_response)
      conn.expects(:get)
        .with('/api/v1/registries/github%20actions/package_names?per_page=10000&sort=name&order=asc&page=2')
        .returns(second_response)

      Repository.stubs(:ecosystem_connection).returns(conn)

      assert_equal Set.new([
        'actions/checkout',
        'actions/setup-node',
        'actions/upload-artifact'
      ]), Repository.github_actions_package_names
    end

    should 'return nil when the package names request is not successful' do
      response = mock('response')
      response.stubs(:success?).returns(false)

      conn = mock('connection')
      conn.expects(:get)
        .with("/api/v1/registries/github%20actions/package_names?per_page=10000&sort=name&order=asc")
        .returns(response)

      Repository.stubs(:ecosystem_connection).returns(conn)

      assert_nil Repository.github_actions_package_names
    end
  end

  context 'previous names' do
    setup do
      @host = create(:github_host)
      @repository = create(:repository, host: @host, full_name: 'Old/Name', owner: 'Old')
    end

    should 'record the old name when full_name changes' do
      @repository.update!(full_name: 'New/Name')

      assert_equal ['old/name'], @repository.previous_names
      assert_equal @repository, @host.find_repository('OLD/name')
      assert_equal @repository, @host.find_repository('new/name')
    end

    should 'not record a case-only change' do
      @repository.update!(full_name: 'old/name')

      assert_equal [], @repository.previous_names
      assert_equal 0, RepositoryPreviousName.count
    end

    should 'point a reused previous name at the most recently renamed repository' do
      @repository.update!(full_name: 'New/Name')
      reuser = create(:repository, host: @host, full_name: 'old/name', owner: 'old')
      reuser.update!(full_name: 'Other/Name')

      assert_equal reuser, @host.find_repository('old/name')
    end

    should 'not reclaim a reused previous name on a later rename' do
      @repository.update!(full_name: 'New/Name')
      reuser = create(:repository, host: @host, full_name: 'old/name', owner: 'old')
      reuser.update!(full_name: 'Other/Name')
      @repository.update!(full_name: 'Newer/Name')

      assert_equal reuser, @host.find_repository('old/name')
      assert_equal @repository, @host.find_repository('new/name')
    end

    should 'prefer a repository currently using the name' do
      @repository.update!(full_name: 'New/Name')
      current = create(:repository, host: @host, full_name: 'old/name', owner: 'old')

      assert_equal current, @host.find_repository('old/name')
    end

    should 'remove previous names when destroyed' do
      @repository.update!(full_name: 'New/Name')
      @repository.destroy

      assert_nil @host.find_repository('old/name')
      assert_equal 0, RepositoryPreviousName.count
    end
  end
end
