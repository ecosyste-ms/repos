module Hosts
  class Github < Base
    class InvalidTagResponse < StandardError; end

    TAG_BATCH_SIZE = 10
    REPOSITORY_ACCEPT = "application/vnd.github.drax-preview+json,application/vnd.github.mercy-preview+json"
    IGNORABLE_EXCEPTIONS = [
      Octokit::Unauthorized,
      Octokit::InvalidRepository,
      # Octokit::RepositoryUnavailable,
      # Octokit::NotFound,
      Octokit::Conflict,
      # Octokit::Forbidden,
      Octokit::InternalServerError,
      Octokit::BadGateway,
      # Octokit::UnavailableForLegalReasons
      Octokit::SAMLProtected
    ]

    def self.api_missing_error_class
      [
        Octokit::NotFound,
        Octokit::RepositoryUnavailable,
        Octokit::UnavailableForLegalReasons
      ]
    end

    def icon
      "github"
    end

    def token_set_key
      "github_tokens"
    end

    def list_tokens
      REDIS.smembers(token_set_key)
    end

    def fetch_random_token
      GithubTokenPool.new.fetch_from_set(token_set_key)
    end

    def add_tokens(tokens)
      REDIS.sadd(token_set_key, tokens)
    end

    def remove_token(token)
      REDIS.srem(token_set_key, token)
    end

    def check_tokens
      list_tokens.each do |token|
        api_client(token).rate_limit!
      rescue Octokit::Unauthorized, Octokit::AccountSuspended
        puts "Removing token #{token}"
        remove_token(token)
      end
    end

    def html_url(repository)
      "https://github.com/#{repository.full_name}"
    end

    def avatar_url(repository, size = 40)
      "https://github.com/#{repository.owner}.png#{"?s=#{size}" if size}"
    end

    def download_url(repository, branch = nil, kind = "branch")
      if kind == "branch"
        branch = repository.default_branch if branch.nil?
        branch = "master" if branch.blank?
        "https://codeload.github.com/#{repository.full_name}/tar.gz/refs/heads/#{branch}"
      else
        branch = "master" if branch.blank?
        "https://codeload.github.com/#{repository.full_name}/tar.gz/#{branch}"
      end
    end

    def tag_url(repository, tag_name)
      "#{url(repository)}/releases/tag/#{tag_name}"
    end

    def watchers_url(repository)
      "#{url(repository)}/watchers"
    end

    def forks_url(repository)
      "#{url(repository)}/network"
    end

    def stargazers_url(repository)
      "#{url(repository)}/stargazers"
    end

    def contributors_url(repository)
      "#{url(repository)}/graphs/contributors"
    end

    def blob_url(repository, sha = nil)
      sha ||= repository.default_branch
      "#{url(repository)}/blob/#{sha}/"
    end

    def commits_url(repository, author = nil)
      author_param = author.present? ? "?author=#{author}" : ""
      "#{url(repository)}/commits#{author_param}"
    end

    def topic_url(topic)
      "#{@host.url}/topics/#{topic}"
    end

    def fetch_repository(id_or_name)
      id_or_name = id_or_name.to_i if /\A\d+\Z/.match?(id_or_name)
      repository_attributes(api_client.repo(id_or_name, accept: REPOSITORY_ACCEPT))
    end

    def with_repository_update(repository)
      return super unless ENV["GITHUB_REPOSITORY_ETAGS_ENABLED"] == "true" && ENV["MEMCACHE_SERVERS"].present?
      return super unless repository.private == false && repository.status.nil? && /\A[1-9]\d*\z/.match?(repository.uuid)

      validator = GithubRepositoryEtag.new(repository)
      token = validator.select_token(token_set_key)
      return super unless token

      client = api_client(token)
      response = client.repo(repository.uuid.to_i, accept: REPOSITORY_ACCEPT, headers: validator.headers)
      if client.last_response.status == 304
        validator.not_modified
      else
        validator.modified if client.last_response.status == 200
        result = yield repository_attributes(response)
        validator.store(client.last_response.headers["etag"]) if client.last_response.status == 200
        result
      end
    end

    def repository_attributes(repo_response)
      return nil if repo_response.nil?
      hash = repo_response.to_hash.with_indifferent_access
      return nil if hash[:private]
      map_repository_data(hash)
    end

    def map_repository_data(hash)
      hash[:scm] = "git"
      hash[:uuid] = hash[:id]
      hash[:license] = hash[:license][:key] if hash[:license]
      hash[:owner] = hash[:owner][:login] if hash[:owner]
      hash[:pull_requests_enabled] = true
      hash[:template] = hash[:is_template]
      hash[:template_full_name] = hash[:template_repository][:full_name] if hash[:template_repository]

      if hash[:fork] && hash[:parent]
        hash[:source_name] = hash[:parent][:full_name]
      end

      hash = hash.transform_values { |v| v.is_a?(String) ? v.gsub(/\000/, "") : v }

      hash.slice(*repository_columns)
    end

    def dependency_tree(repository)
      middleware = Octokit.middleware.dup
      middleware.delete(Faraday::Retry::Middleware)
      client = api_client(nil, middleware: middleware, connection_options: { request: { open_timeout: 2, timeout: 6 } })
      base = Octokit::Repository.path(repository.full_name)
      details = JSON.parse(client.agent.call(:get, base).body)
      return unless details.is_a?(Hash) && details["private"] == false && details["visibility"] == "public"

      branch = CGI.escapeURIComponent(repository.default_branch.presence || "master")
      commit = client.agent.call(:get, "#{base}/commits/heads/#{branch}", headers: { accept: "application/vnd.github.sha" }).body.strip
      return unless commit.match?(/\A[0-9a-f]{40}\z/)

      response = client.agent.call(:get, "#{base}/git/trees/#{commit}", query: { recursive: true })
      tree = JSON.parse(response.body)
      return unless tree.is_a?(Hash) && tree["truncated"] == false && tree["tree"].is_a?(Array)

      files = tree["tree"].filter_map do |entry|
        return unless entry.is_a?(Hash)
        next if %w[tree commit].include?(entry["type"]) || entry["mode"] == "120000"
        return unless entry["type"] == "blob" && %w[100644 100755].include?(entry["mode"])

        entry.slice("path", "size", "sha")
      end
      { commit: commit, complete: true, tree: files }
    rescue GithubRateLimitUnavailable, Octokit::Error, Faraday::Error, JSON::ParserError
      nil
    end

    def get_file_list(repository)
      path = "#{Octokit::Repository.path(repository.full_name)}/git/trees/#{repository.default_branch}"
      # Read paths without building a Sawyer resource for every entry.
      response = api_client.agent.call(:get, Addressable::URI.parse(path).normalize.to_s, query: { recursive: true })
      tree = JSON.parse(response.body)
      paths = tree.fetch("tree").filter_map { |entry| entry["path"] if entry["type"] == "blob" }
      yield paths, tree["truncated"] if block_given?
      paths
    rescue *IGNORABLE_EXCEPTIONS, Octokit::NotFound, Octokit::RepositoryUnavailable, Octokit::UnavailableForLegalReasons
      nil
    end

    def get_file_contents(repository, path)
      file = api_client.contents(repository.full_name, path: path)
      {
        sha: file.sha,
        content: file.content.present? ? Base64.decode64(file.content) : file.content
      }
    rescue URI::InvalidURIError
      nil
    rescue *IGNORABLE_EXCEPTIONS, Octokit::NotFound, Octokit::RepositoryUnavailable, Octokit::UnavailableForLegalReasons
      nil
    end

    def download_tags(repository, &)
      tags, complete, status = fetch_tags(repository, &)
      skip_releases = status == :unchanged_releases || (status == :no_releases && !repository.releases.exists?)
      return :no_releases if skip_releases && tags.blank?
      return complete if tags.blank?

      now = Time.current
      existing_tags = repository.tags.pluck(:name, :sha).to_h
      remote_names = tags.map { |tag| tag[:name] }
      tags = tags.select { |tag| tag[:sha] }

      moved_tags = tags.select do |tag|
        existing_tags.key?(tag[:name]) && existing_tags[tag[:name]] != tag[:sha]
      end
      moved_tags.each do |tag|
        repository.tags.where(name: tag[:name]).update_all(
          sha: tag[:sha],
          kind: tag[:kind],
          published_at: tag[:published_at],
          dependencies_parsed_at: nil,
          dependency_job_id: nil,
          updated_at: now
        )
      end
      if moved_tags.any?
        moved_tag_ids = repository.tags.where(name: moved_tags.map { |tag| tag[:name] }).select(:id)
        repository.releases.where(tag_id: moved_tag_ids).update_all(updated_at: now)
      end

      new_tags = tags.reject { |tag| existing_tags.key?(tag[:name]) }
      if new_tags.any?
        tag_records = new_tags.map do |tag|
          tag.merge(repository_id: repository.id, created_at: now, updated_at: now)
        end
        Tag.insert_all(tag_records)
        repository.link_releases_to_tags(tag_names: new_tags.map { |tag| tag[:name] }, now: now)
      end

      if complete
        orphan_tag_ids = repository.tags.where.not(name: remote_names).pluck(:id)
        if orphan_tag_ids.any?
          repository.releases.where(tag_id: orphan_tag_ids).update_all(tag_id: nil, updated_at: now)
          orphan_manifest_ids = Manifest.where(tag_id: orphan_tag_ids).pluck(:id)
          Dependency.where(manifest_id: orphan_manifest_ids).delete_all if orphan_manifest_ids.any?
          Manifest.where(id: orphan_manifest_ids).delete_all if orphan_manifest_ids.any?
          Tag.where(id: orphan_tag_ids).delete_all
        end
      end

      repository.update_columns(tags_count: repository.tags.count)
      return :no_releases if skip_releases

      complete || status == :capped
    rescue *IGNORABLE_EXCEPTIONS, Octokit::NotFound, Octokit::RepositoryUnavailable, Octokit::UnavailableForLegalReasons
      nil
    end

    def download_releases(repository)
      releases, complete, signal = fetch_releases(repository)
      return :failed if releases.empty? && !complete

      # Get existing release UUIDs in one query
      release_uuids = releases.map { |release| release[:uuid].to_s }
      existing_rows = repository.releases.where(uuid: release_uuids).pluck(:id, :uuid, :immutable, :tag_id, :assets)
      existing_releases = existing_rows.to_h { |_id, uuid, immutable, _tag_id, _assets| [uuid, immutable] }
      existing_assets = existing_rows.to_h { |_id, uuid, _immutable, _tag_id, assets| [uuid, assets] }
      existing_ids = existing_rows.to_h { |id, uuid, _immutable, _tag_id, _assets| [uuid, id] }
      unlinked_uuids = existing_rows.select { |_id, _uuid, _immutable, tag_id, _assets| tag_id.nil? }.map { |row| row[1] }.to_set

      # Refresh immutability when the stored value differs from GitHub
      changed_releases = releases.select do |release|
        uuid = release[:uuid].to_s
        existing_releases.key?(uuid) && existing_releases[uuid] != release[:immutable]
      end
      now = Time.current
      changed_releases.group_by { |release| release[:immutable] }.each do |immutable, grouped_releases|
        uuids = grouped_releases.map { |release| release[:uuid].to_s }
        repository.releases.where(uuid: uuids).update_all(
          immutable: immutable,
          last_synced_at: now,
          updated_at: now
        )
      end

      changed_assets = {}
      releases.each do |release|
        uuid = release[:uuid].to_s
        next unless existing_assets.key?(uuid) && !release[:assets].nil?

        fetched_assets = JSON.parse(release[:assets].to_json)
        next if fetched_assets == existing_assets[uuid]

        changed_assets[existing_ids.fetch(uuid)] = release[:assets]
      end
      Release.update_assets(changed_assets, now)

      # Filter out existing releases
      new_releases = releases.reject { |release| existing_releases.key?(release[:uuid].to_s) }

      if new_releases.any?
        tag_ids = repository.tags.where(name: new_releases.map { |release| release[:tag_name] }).pluck(:name, :id).to_h

        # Prepare records for bulk insert
        release_records = new_releases.map do |release|
          release.merge(
            repository_id: repository.id,
            tag_id: tag_ids[release[:tag_name]],
            created_at: now,
            updated_at: now
          )
        end

        # Bulk insert new releases only
        Release.insert_all(release_records)
        repository.tags.where(id: tag_ids.values).update_all(updated_at: now) if tag_ids.any?
      end

      unlinked_tag_names = releases.select { |release| unlinked_uuids.include?(release[:uuid].to_s) }.map { |release| release[:tag_name] }
      repository.link_releases_to_tags(tag_names: unlinked_tag_names, now: now) if unlinked_tag_names.any?

      if complete
        removed_releases = repository.releases.where.not(uuid: release_uuids)
        repository.tags.where(id: removed_releases.select(:tag_id)).update_all(updated_at: now)
        removed_releases.delete_all
      end

      GithubReleaseSignal.store(repository, complete ? signal : nil)
      nil
    rescue *IGNORABLE_EXCEPTIONS, Octokit::NotFound, Octokit::RepositoryUnavailable, Octokit::UnavailableForLegalReasons
      :failed
    end

    def fetch_releases(repository, max_pages: 10)
      client = api_client(nil, auto_paginate: false)
      releases = []
      response = client.releases(repository.full_name, per_page: 100)
      releases.concat(response)

      last_resp = client.last_response
      pages_fetched = 1
      while pages_fetched < max_pages && last_resp.rels[:next]
        last_resp = last_resp.rels[:next].get
        releases.concat(last_resp.data)
        pages_fetched += 1
      end
      complete = last_resp.rels[:next].blank?

      mapped = releases.map do |release|
        {
          uuid: release.id,
          tag_name: release.tag_name,
          target_commitish: release.target_commitish,
          name: release.name,
          body: release.body.try(:delete, "\u0000"),
          draft: release.draft,
          prerelease: release.prerelease,
          immutable: release.immutable,
          created_at: release.created_at,
          published_at: release.published_at,
          author: release.author.try(:login),
          assets: release.assets.map { |a| a.to_hash.with_indifferent_access },
          last_synced_at: Time.now
        }
      end
      [mapped, complete, GithubReleaseSignal.from_rest(releases)]
    rescue *IGNORABLE_EXCEPTIONS, Octokit::NotFound, Octokit::UnprocessableEntity, Octokit::RepositoryUnavailable, Octokit::UnavailableForLegalReasons
      [[], false]
    rescue Octokit::Error => error
      raise unless tag_rate_limited?(error)

      defer_tag_request(error.response_headers)
    end

    def load_owner_repos_names(owner, max_pages: 10, include_forks: true)
      client = api_client(nil, auto_paginate: false)
      names = []
      page = client.repos(owner.login, type: "all", per_page: 100)

      last_resp = client.last_response
      max_pages.times do |index|
        page.each do |repo|
          next if !include_forks && repo[:fork]

          yield repo if block_given?
          names << repo[:full_name]
        end
        break if index + 1 == max_pages || !last_resp.rels[:next]

        last_resp = last_resp.rels[:next].get
        page = last_resp.data
      end

      names
    rescue *IGNORABLE_EXCEPTIONS, Octokit::NotFound
      []
    end

    LISTING_FIELDS = %i[id node_id created_at updated_at pushed_at description homepage size
                        stargazers_count language has_issues forks_count mirror_url archived
                        open_issues_count license topics default_branch is_template].freeze

    def refresh_unchanged_listings(owner, listings, cutoff)
      listings = listings.select do |name, item|
        item[:private] == false && item[:fork] == false && item[:owner]&.dig(:login) == owner.login &&
          name.split('/').first == owner.login && item[:node_id].present? && item[:created_at].present? &&
          LISTING_FIELDS.all? { |field| item.key?(field) }
      end
      return [] if listings.size < 2

      stale = @host.repositories.where(status: nil, private: false, fork: false)
        .where('last_synced_at <= ?', cutoff).where.not(tags_count: nil)
      candidates = stale.where(uuid: listings.values.map { |item| item[:id].to_s }).select do |repo|
        item = listings[repo.full_name]
        next false unless item && item[:id].to_s == repo.uuid

        repo.assign_host_attributes(repository_attributes(item))
        !repo.changed?
      end
      return [] if candidates.size < 2

      candidates.in_groups((candidates.size / 100.0).ceil, false).flat_map do |batch|

        ids = batch.map { |repo| listings.fetch(repo.full_name)[:node_id] }
        details = listing_details(ids)
        unchanged = batch.select do |repo|
          details[repo.full_name] == [repo.uuid, repo.subscribers_count, repo.template_full_name]
        end
        next [] if unchanged.empty?

        synced_at = Time.current
        identities = unchanged.map { |repo| [repo.id, repo.uuid, repo.full_name, repo.last_synced_at] }
        updated = stale.where([:id, :uuid, :full_name, :last_synced_at] => identities).update_all(last_synced_at: synced_at)
        if updated != unchanged.size
          refreshed = @host.repositories.where(id: unchanged.map(&:id), last_synced_at: synced_at).pluck(:id)
          unchanged.select! { |repo| refreshed.include?(repo.id) }
        end
        GithubRepositoryEtag.renew(unchanged, synced_at) if unchanged.any?
        unchanged.map(&:full_name)
      end
    end

    def listing_details(ids)
      token = fetch_random_token
      return {} unless token

      query = <<~GRAPHQL
        query($ids: [ID!]!) {
          nodes(ids: $ids) {
            ... on Repository {
              databaseId nameWithOwner isPrivate isFork
              templateRepository { nameWithOwner }
              watchers { totalCount }
            }
          }
        }
      GRAPHQL
      response = api_client(token).post("/graphql", { query: query, variables: { ids: ids } }.to_json).to_h
      return {} if response[:errors].present?

      Array(response.dig(:data, :nodes)).compact.each_with_object({}) do |node, counts|
        next unless node[:isPrivate] == false && node[:isFork] == false && node.dig(:watchers, :totalCount).is_a?(Integer)

        next unless node.key?(:templateRepository)
        template = node.dig(:templateRepository, :nameWithOwner)
        next if node[:templateRepository] && template.blank?

        counts[node[:nameWithOwner]] = [node[:databaseId].to_s, node[:watchers][:totalCount], template]
      end
    rescue Octokit::Error, Faraday::Error, GithubRateLimitUnavailable
      {}
    end

    def fetch_tags(repository, max_pages: 10)
      tags = []
      cursor = nil
      valid = true
      releases = nil
      max_pages.times do
        res = if cursor
          fetch_tags_graphql(repository, cursor)
        elsif block_given?
          yield
        else
          fetch_tags_graphql(repository)
        end
        releases = res&.dig(:data, :repository, :releases) unless cursor
        refs = res&.dig(:data, :repository, :refs)
        return [nil, false] if !refs && cursor.nil?
        return [tags, false] unless refs && refs[:nodes].is_a?(Array)

        page = map_tags(refs[:nodes])
        tags.concat(page)
        valid &&= res[:errors].blank? && page.size == refs[:nodes].size
        info = refs[:pageInfo] || {}
        if info[:hasNextPage] == false
          return [tags, false] unless valid
          return [tags, true, :no_releases] if releases&.dig(:totalCount) == 0
          return [tags, true, :unchanged_releases] if GithubReleaseSignal.unchanged?(repository, releases)

          return [tags, true]
        end
        return [tags, false] unless info[:hasNextPage] == true && info[:endCursor].present?
        cursor = info[:endCursor]
      end
      [tags, false, valid ? :capped : nil]
    end

    def fetch_tags_graphql(repository, cursor = nil)
      tag_query("{ #{tag_field(repository, cursor)} }")
    end

    def download_tag_batch(repositories, isolate_errors: false)
      return if repositories.empty?

      response = fetch_tag_pages(repositories)
      repositories.each do |repo|
        key = "r#{repo.id}"
        page = response.dig(:data, key.to_sym)
        error = response[:errors]&.find { |item| item[:path].blank? || item[:path].first == key }
        if error || !page&.dig(:refs, :nodes).is_a?(Array)
          yield repo, error&.dig(:type)
        else
          begin
            repo.download_tags { { data: { repository: page } } }
          rescue Octokit::Error, Faraday::Error
            raise unless isolate_errors

            yield repo
          end
        end
      end
    end

    def defer_tag_request(headers)
      Appsignal.increment_counter('github_tags_upstream_error', 1, reason: 'rate_limited')
      raise GithubRateLimitUnavailable.new(GithubTokenPool.new.retry_after(headers))
    end

    def tag_rate_limited?(error)
      Octokit::RATE_LIMITED_ERRORS.include?(error.class) || error.response_status == 429
    end

    def fetch_tag_pages(repositories)
      fields = repositories.map { |repo| "r#{repo.id}: #{tag_field(repo)}" }
      tag_query("{ #{fields.join(" ")} }")
    rescue Octokit::ServerError, Faraday::TimeoutError, Faraday::ConnectionFailed, *IGNORABLE_EXCEPTIONS
      {}
    end

    def tag_field(repository, cursor = nil)
      <<~GRAPHQL
          repository(owner: #{repository.owner.to_json}, name: #{repository.project_name.to_json}) {
            #{'releases(first: 1, orderBy: {field: CREATED_AT, direction: DESC}) { totalCount nodes { databaseId publishedAt updatedAt } }' unless cursor}
            refs(
              refPrefix: "refs/tags/"
              orderBy: {field: TAG_COMMIT_DATE, direction: DESC}
              first: 100
              #{", after: #{cursor.to_json}" if cursor.present?}
            ) {
              pageInfo{
                startCursor
                hasNextPage
                endCursor
              }
              nodes {
                name
                target {
                  __typename
                  ... on Commit{
                    oid
                    committer{
                      ... on GitActor {
                        date
                      }
                    }
                  }
                  ... on Tag {
                    target {
                      ... on GitObject {
                        oid
                      }
                    }
                    tagger {
                      ... on GitActor {
                        date
                      }
                    }
                  }
                }
              }
            }
          }
      GRAPHQL
    end

    def tag_query(query)
      response = api_client.agent.call(:post, "/graphql", { query: query }.to_json)
      if response.body.blank? || response.body.match?(/\A\s*(?:<!doctype html|<html\b)/i)
        reason = response.body.blank? ? 'empty' : 'html'
        Appsignal.increment_counter('github_tags_upstream_error', 1, reason: reason)
        raise InvalidTagResponse, "GitHub tag query returned #{reason} content"
      end
      result = JSON.parse(response.body, symbolize_names: true)
      if result[:errors]&.any? { |error| error[:type] == 'RATE_LIMITED' }
        defer_tag_request(response.headers)
      end
      result
    rescue Octokit::Error => error
      raise unless tag_rate_limited?(error)

      defer_tag_request(error.response_headers)
    end

    def map_tags(nodes)
      nodes.filter_map do |tag|
        next unless tag && tag[:name].present?
        target = tag[:target]
        next unless target

        case target[:__typename]
        when "Tree", "Blob"
          # Keep the ref name for cleanup without importing a non-commit target.
          { name: tag[:name] }
        when "Tag"
          sha = target.dig(:target, :oid)
          next if sha.blank?
          { name: tag[:name], sha: sha, published_at: target.dig(:tagger, :date), kind: "tag" }
        when "Commit"
          next if target[:oid].blank?
          { name: tag[:name], sha: target[:oid], published_at: target.dig(:committer, :date), kind: "commit" }
        end
      end
    end

    def fetch_owner(login)
      query = <<-GRAPHQL
        {
          repositoryOwner(login: "#{login}") {
            login
            __typename
            ... on User {
              hasSponsorsListing
              name
              databaseId
              bio
              email
              websiteUrl
              location
              twitterUsername
              avatarUrl
              company
              followers {
                totalCount
              }
              following {
                totalCount
              } 
            }
            ... on Organization{
              hasSponsorsListing
              name
              databaseId
              description
              email
              websiteUrl
              location
              twitterUsername
              avatarUrl
            }
          }
        }
      GRAPHQL
      res = api_client.post("/graphql", {query: query}.to_json).to_h
      return nil unless res && res[:data] && res[:data][:repositoryOwner].present?
      kind = res[:data][:repositoryOwner][:__typename].downcase

      hash = {
        login: res[:data][:repositoryOwner][:login],
        name: res[:data][:repositoryOwner][:name],
        uuid: res[:data][:repositoryOwner][:databaseId],
        description: res[:data][:repositoryOwner][:description] || res[:data][:repositoryOwner][:bio],
        email: res[:data][:repositoryOwner][:email],
        website: res[:data][:repositoryOwner][:websiteUrl],
        location: res[:data][:repositoryOwner][:location],
        twitter: res[:data][:repositoryOwner][:twitterUsername],
        company: res[:data][:repositoryOwner][:company],
        kind: kind,
        avatar_url: res[:data][:repositoryOwner][:avatarUrl],
        followers: res.dig(:data, :repositoryOwner, :followers, :totalCount),
        following: res.dig(:data, :repositoryOwner, :following, :totalCount),
        metadata: {
          has_sponsors_listing: res[:data][:repositoryOwner][:hasSponsorsListing]
        }
      }
      if kind == "organization"
        begin
          rest_res = api_client.organization(login)
          hash[:followers] = rest_res[:followers]
          hash[:following] = rest_res[:following]
        rescue
          nil
        end
      elsif ENV["SKIP_USER_REPOS"].present?
        return nil
      end
      hash
    end

    def recently_changed_repo_names(since = 1.hour)
      first_response = load_repo_names
      return [] if first_response.blank?
      names = Array(first_response["names"])
      most_recent = first_response["newest"]["created_at"]
      target_time = Time.parse(most_recent) - since
      next_id = first_response["oldest"]["id"]

      next_response = load_repo_names(next_id)
      return names.uniq if next_response.blank?
      names = (names + next_response["names"]).uniq
      next_id = next_response["oldest"]["id"]

      while Time.parse(next_response["oldest"]["created_at"]) > target_time
        next_response = load_repo_names(next_id)
        break if next_response.blank?
        names = (names + next_response["names"]).uniq
        next_id = next_response["oldest"]["id"]
      end

      names.uniq
    end

    def sync_repos_with_tags
      data = load_repos_with_tags
      return if data.nil?
      names = data.map { |r| r["repository"] }.uniq
      host = Host.find_by_name("GitHub")
      names.each do |name|
        repository = host.find_repository(name.downcase)
        if repository
          repository.download_tags_async
        else
          host.sync_repository_async(name)
        end
      end
    end

    def load_repos_with_tags(id = nil)
      connection = ecosystem_connection(TIMELINE_DOMAIN)
      begin
        resp = connection.get("/api/v1/events?per_page=100&event_type=ReleaseEvent&before=#{id}") do |req|
          req.options.timeout = 5
        end

        if resp.success?
          Oj.load(resp.body) || []
        else
          []
        end
      rescue Faraday::Error
        []
      end
    end

    def load_repo_names(id = nil)
      puts "loading repo names since #{id}"
      connection = ecosystem_connection(TIMELINE_DOMAIN)
      path = "/api/v1/events/repository_names"
      path = "#{path}?before=#{id}" if id.present?
      begin
        resp = connection.get(path) do |req|
          req.options.timeout = 5
        end

        if resp.success?
          Oj.load(resp.body)
        else
          {}
        end
      rescue Faraday::Error
        {}
      end
    end

    def events_for_repo(full_name, event_type: nil, per_page: 100)
      connection = ecosystem_connection(TIMELINE_DOMAIN)
      path = "/api/v1/events/#{full_name}?per_page=#{per_page}"
      path = "#{path}&event_type=#{event_type}" if event_type.present?

      begin
        resp = connection.get(path) do |req|
          req.options.timeout = 5
        end

        if resp.success?
          Oj.load(resp.body)
        else
          {}
        end
      rescue Faraday::Error
        {}
      end
    end

    def attempt_load_from_timeline(full_name)
      events = events_for_repo(full_name, event_type: "PullRequestEvent", per_page: 1)
      return nil if events.blank?
      events.first["payload"]["pull_request"]["base"]["repo"].to_hash.with_indifferent_access
    rescue
      nil
    end

    private

    def api_client(token = nil, options = {})
      token = fetch_random_token if token.nil?
      Octokit::Client.new({access_token: token, auto_paginate: true}.merge(options))
    end
  end
end
