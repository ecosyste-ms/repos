module Hosts
  class Base
    include EcosystemApiClient

    def repository_columns
      [
        :uuid,
        :full_name,                                                                       
        :owner,                                                                           
        :description,                                                                     
        :fork,                                                                            
        :created_at,                                                                      
        :updated_at,                                                                      
        :pushed_at,                                                                       
        :homepage,                                                                        
        :size,                                                                            
        :stargazers_count,                                                                                                                          
        :language,                                                                        
        :has_issues,                                                                      
        :forks_count,
        :mirror_url,
        :archived,
        :open_issues_count,
        :license,
        :topics,
        :default_branch,
        :subscribers_count,
        :private,
        :logo_url,
        :pull_requests_enabled,
        :scm,
        :status,
        :source_name,
        :template,
        :template_full_name
        # :allow_forking,
        # :has_projects,
        # :has_downloads,
        # :has_wiki,
        # :has_pages,
        # :is_template,
        # :disabled,
        # :visibility,
      ]
    end

    def initialize(host)
      @host = host
    end

    def icon
      @host.kind
    end

    def host_version
      nil
    end

    def purl_type
      @host.kind.downcase
    end

    def url(repository)
      "#{@host.url}/#{repository.full_name}"
    end

    def html_url(repository)
      url(repository)
    end

    def issues_url(repository)
      "#{url(repository)}/issues"
    end

    def source_url(repository)
      "#{@host.url}/#{repository.source_name}"
    end

    def raw_url(repository, sha = nil)
      sha ||= repository.default_branch
      "#{url(repository)}/raw/#{sha}/"
    end

    def compare_url(repository, branch_one, branch_two)
      "#{url(repository)}/compare/#{branch_one}...#{branch_two}"
    end

    def watchers_url
      nil
    end

    def forks_url
      nil
    end

    def stargazers_url
      nil
    end

    def contributors_url
      nil
    end

    def download_url(repository, branch = nil, kind = "branch")
      # For hosts that don't implement their own download_url, return nil
      # as we don't know their archive URL format
      nil
    end

    def topic_url(topic)
      nil
    end

    def recent_names(since, order:, timestamp:, name:)
      cutoff = (Time.current - since).change(usec: 0)
      names = Set.new
      page = 1

      loop do
        repos = load_repo_names(page, order)
        break if repos.blank?

        previous_size = names.size
        older = false
        repos.each do |repo|
          next unless repo && repo[name].present?
          time = repo[timestamp]
          time = Time.iso8601(time) if time.is_a?(String)
          next unless time.respond_to?(:to_time)
          if time < cutoff
            older = true
          else
            names.add(repo[name])
            return names.to_a if names.size >= Host::RECENT_ACTIVITY_LIMIT
          end
        rescue ArgumentError
          next
        end
        break if older || names.size == previous_size

        page += 1
      end
      names.to_a
    end

    def recently_changed_repo_names(since=10.minutes)
      []
    end

    def avatar_url(repository, size = 60)
      nil
    end

    def get_file_list(repository)
      connection = ecosystem_connection(ARCHIVES_DOMAIN)
      response = connection.get("/api/v1/archives/list?url=#{CGI.escape(download_url(repository))}")
      files_and_folders = JSON.parse(response.body)
      files_and_folders.reject{|f| files_and_folders.any?{|ff| ff.starts_with?(f+'/')}}
    rescue
      []
    end

    def host_http_client(path = '/')
      @host.http_client(path)
    end

    def host_api_client
      @host.api_client
    end

    def download_fork_source(token = nil)
      self.class.fetch_repository(repository.source_name, token) if download_fork_source?
    end

    def download_fork_source?
      repository.fork? && repository.source_name.present? && repository.source.nil?
    end

    def self.format(host_type)
      case host_type.try(:downcase)
      when 'github'
        'GitHub'
      when 'gitlab'
        'GitLab'
      when 'bitbucket'
        'Bitbucket'
      end
    end

    def formatted_host
      self.class.format(repository.host_type)
    end

    def repository_owner_class
      RepositoryOwner.const_get(repository.host_type.capitalize)
    end

    def repository_id_or_name(repository)
      repository.id_or_name
    end

    def with_repository_update(repository)
      yield fetch_repository(repository_id_or_name(repository))
    end

    def update_from_host(repository, token = nil, retrying_clash = nil)
      with_repository_update(repository) do |r|
        return unless r.present?
        
        return if r[:created_at].blank? || r[:full_name].blank?
        if repository.status == 'Removed' && repository.uuid.present?
          return unless repository.uuid == (r[:uuid] || r[:id]).to_s
        end
        
        if repository.full_name&.downcase != r[:full_name]&.downcase
          clash = repository.host.repositories.find_by('lower(full_name) = ?', r[:full_name]&.downcase)
          if clash
            return if retrying_clash
            update_from_host(clash, nil, true)
            return if clash.reload.full_name.casecmp?(r[:full_name])
          end
          repository.full_name = r[:full_name]
        end
        
        repository.uuid = r[:id] if r[:id].present?
        repository.assign_host_attributes(r)
        repository.tags_count = repository.tags.count if repository.tags_count.nil?
        if repository.changed?
          repository.last_synced_at = Time.now
          if repository.pushed_at_changed?
            repository.files_changed = true
          end
          begin
            repository.save!
            repository.ping_packages_async
          rescue ActiveRecord::RecordNotUnique
            return
          end
          # repository.download_tags_async
        else
          repository.update_column(:last_synced_at, Time.now) or return
        end
      end
    rescue *Array(self.class.api_missing_error_class)
      repository.mark_removed
      nil
    rescue *self.class::IGNORABLE_EXCEPTIONS => e
      p e
      nil
    end

    def fetch_repository(id_or_name, token = nil)
      # to be implemented by subclasses
    end

    def crawl_repositories_async
      # to be implemented by subclasses
    end

    def crawl_repositories
      # to be implemented by subclasses
    end

    def download_tags(repository)
      # to be implemented by subclasses
    end

    def download_releases(repository)
      # to be implemented by subclasses
    end

    def blob_url(repository, sha = nil)
      # to be implemented by subclasses
    end

    private

    attr_reader :repository
  end
end
