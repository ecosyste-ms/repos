class Repository < ApplicationRecord
  include EcosystemApiClient

  class ParserBadGateway < Faraday::ServerError; end

  GITLAB_PENDING_KEY = "repositories:#{Rails.env}:inactive_gitlab"
  INACTIVE_SYNC_BATCH_SIZE = 3_000
  INACTIVE_SYNC_CURSOR_KEY = 'repositories:inactive_sync_cursor'
  INACTIVE_SYNC_END_ID_KEY = 'repositories:inactive_sync_end_id'
  SYNC_FRESHNESS = 1.week

  belongs_to :host
  include CachedHost

  before_destroy -> { RepositoryUsage.remove_repository(self) }, prepend: true
  after_update_commit :enqueue_usage_update, if: -> { saved_change_to_usage_updated_at? || saved_change_to_dependencies_parsed_at? }

  has_many :manifests, dependent: :destroy
  has_many :tags, dependent: :delete_all
  has_many :releases, dependent: :delete_all

  has_many :repository_usages, dependent: :delete_all
  has_one :scorecard, dependent: :destroy
  has_many :repository_previous_names, dependent: :delete_all

  before_save -> { add_previous_name(full_name_was) }, if: -> { persisted? && full_name_changed? }
  after_save :save_previous_names, if: :saved_change_to_previous_names?

  before_destroy :delete_tag_manifests, prepend: true

  scope :owner, ->(owner) { where(owner: owner) }
  scope :subgroup, ->(owner, subgroup) { where(owner: owner).where("lower(full_name) ilike ?", "#{owner}/#{subgroup}/%") }
  scope :language, ->(language) { where(language: language) }
  scope :forked, ->(fork) { where(fork: fork) }
  scope :archived, ->(archived) { where(archived: archived) }
  scope :active, -> { archived(false) }
  scope :source, -> { forked(false) }
  scope :no_topic, -> { where("topics = '{}'") }
  scope :with_topics, -> { where("topics != '{}'") }
  scope :topic, ->(topic) { where("topics @> ARRAY[?]::varchar[]", topic) }
  scope :with_commit_stats, -> { where("length(commit_stats::text) > 2") }
  scope :starred, -> { where("stargazers_count > 0") }
  scope :minimum_stars, ->(stars) { where("stargazers_count >= ?", stars) }

  scope :created_after, ->(date) { where("created_at > ?", date) }
  scope :updated_after, ->(date) { where("updated_at > ?", date) }

  scope :with_manifests, -> { joins(:manifests).group(:id) }
  scope :without_manifests, -> { includes(:manifests).where(manifests: {repository_id: nil}) }

  scope :with_funding, -> { where("metadata->'funding' is not null") }

  scope :with_metadata, -> { where("length(metadata::text) > 2") }
  scope :has_scorecard, -> { joins(:scorecard) }

  scope :not_removed, -> { where("repositories.status IS DISTINCT FROM 'Removed'") }

  def self.visible_for_listing
    owner_sql = "coalesce(repositories.owner, split_part(repositories.full_name, '/', 1))"
    scope = joins(:host).where(private: false)
      .not_removed
      .where("repositories.full_name ~ '[^[:space:]]' AND #{owner_sql} ~ '[^[:space:]]'")
    blocked = blocked_topics
    scope = scope.where("NOT coalesce(repositories.topics && ARRAY[?]::varchar[], false)", blocked) if blocked.any?
    scope.where(<<~SQL)
      NOT EXISTS (
        SELECT 1 FROM owners
        WHERE owners.host_id = repositories.host_id AND owners.hidden
          AND lower(owners.login) = lower(#{owner_sql})
      )
    SQL
  end

  def visible_for_listing?
    self.class.visible_for_listing.exists?(id: id)
  end

  def self.visible_in_order(page_ids, host_id: nil)
    scope = visible_for_listing.where(id: page_ids).preload(:host, :scorecard)
    scope = scope.where(host_id: host_id) if host_id
    records = scope.index_by(&:id)
    page_ids.filter_map { |id| records[id] }
  end

  def self.sortable_columns
    {
      'id' => 'repositories.id',
      'updated_at' => 'repositories.updated_at',
      'created_at' => 'repositories.created_at',
      'last_synced_at' => 'repositories.last_synced_at',
      'stargazers_count' => 'repositories.stargazers_count',
      'forks_count' => 'repositories.forks_count',
      'open_issues_count' => 'repositories.open_issues_count',
      'subscribers_count' => 'repositories.subscribers_count',
      'size' => 'repositories.size',
      'pushed_at' => 'repositories.pushed_at',
      'full_name' => 'repositories.full_name',
      'language' => 'repositories.language',
      'tags_count' => 'repositories.tags_count',
    }
  end

  def self.dependent_sortable_columns
    sortable_columns.except('last_synced_at')
  end

  def self.host_sortable_columns
    {
      'full_name' => 'lower(repositories.full_name)',
    }
  end

  self.record_timestamps = false

  def self.blocked_topics
    return [] unless ENV['BLOCKED_TOPICS'].present?
    ENV['BLOCKED_TOPICS'].split(',').map(&:strip)
  end

  def self.topics
    # TODO(DB_PERF): topics query disabled 2026-01-10
    # unnest(topics) on 297M rows is extremely slow even with caching
    # Consider: materialized view, pre-computed table, or async background job
    # if self == Repository
    #   Rails.cache.fetch("topics", expires_in: 1.week) do
    #     Repository.connection.select_rows("SELECT topics, COUNT(topics) AS topics_count FROM (SELECT id, unnest(topics) AS topics FROM repositories WHERE topics IS NOT NULL AND array_length(topics, 1) > 0) AS foo GROUP BY topics ORDER BY topics_count DESC, topics ASC LIMIT 10000;")
    #   end
    # else
    #   Rails.cache.fetch("host/#{id}/topics", expires_in: 1.week) do
    #     Repository.connection.select_rows("SELECT topics, COUNT(topics) AS topics_count FROM (SELECT id, unnest(topics) AS topics FROM repositories WHERE topics IS NOT NULL AND array_length(topics, 1) > 0) AS foo GROUP BY topics ORDER BY topics_count DESC, topics ASC LIMIT 10000;")
    #   end
    # end
    []
  end

  def self.enqueue_inactive_sync_batch(batch_size: INACTIVE_SYNC_BATCH_SIZE)
    sweep_end_id = REDIS.get(INACTIVE_SYNC_END_ID_KEY).presence&.to_i
    unless sweep_end_id
      sweep_end_id = maximum(:id)
      return 0 unless sweep_end_id

      REDIS.set(INACTIVE_SYNC_END_ID_KEY, sweep_end_id)
    end

    cursor = REDIS.get(INACTIVE_SYNC_CURSOR_KEY).to_i
    rows = where(id: (cursor + 1)..sweep_end_id).order(:id).limit(batch_size).pluck(:id, :host_id)
    gitlab_id = Host.find_by_name('gitlab.com')&.id
    gitlab, other = rows.partition { |_, host_id| gitlab_id && host_id == gitlab_id }
    REDIS.zadd(GITLAB_PENDING_KEY, gitlab.map { |id, _| [id, id] }) if gitlab.any?

    if rows.empty?
      REDIS.del(INACTIVE_SYNC_CURSOR_KEY, INACTIVE_SYNC_END_ID_KEY)
      return 0
    end

    enqueue_inactive_ids(other.map(&:first)) if other.any?
    REDIS.set(INACTIVE_SYNC_CURSOR_KEY, rows.last.first)
    rows.size
  end

  def self.enqueue_pending_gitlab_syncs
    return if REDIS.exists?(GitlabRateLimit::PAUSE_KEY)

    ids = REDIS.zrange(GITLAB_PENDING_KEY, 0, 999).map(&:to_i)
    return if ids.empty?

    start = GitlabRateLimit.reserve(ids.size)
    times = ids.each_index.map { |i| start + i * GitlabRateLimit::SLOT_MS / 1000.0 }
    enqueue_inactive_ids(ids, queue: 'gitlab', at: times)
    REDIS.zrem(GITLAB_PENDING_KEY, ids)
  end

  def self.enqueue_inactive_ids(ids, queue: 'default', at: nil)
    Sidekiq::Client.push_bulk(
      'class' => 'SyncInactiveRepositoryWorker',
      'queue' => queue,
      'args' => ids.map { |id| [id] },
      'at' => at
    )
  end

  def self.parse_dependencies_async
    schedule_pending_dependency_polls
    return if Sidekiq::Queue.new("dependencies").size > 2_000
    key = "repositories:missing_dependencies:cursor"
    cursor = REDIS.get(key).to_i
    ids = where(status: nil, fork: false, dependencies_parsed_at: nil, dependency_job_id: nil)
      .where("id > ?", cursor).order(:id).limit(2000).pluck(:id)
    if ids.any?
      cooldowns = REDIS.mget(*ids.map { |id| "repositories:dependency_failure:#{id}" })
      eligible = ids.zip(cooldowns).filter_map { |id, failed| id unless failed }
      schedule_dependency_sweep(eligible.map { |id| [id] })
    end
    REDIS.set(key, ids.size == 2000 ? ids.last : 0)
  end

  def self.schedule_pending_dependency_polls
    key = "repositories:pending_dependencies:cursor"
    cursor = REDIS.get(key).to_i
    # Bound the scan when pending jobs are sparse.
    last_id = maximum(:id).to_i
    upper = [cursor + 1_000_000, last_id].min
    rows = not_removed.where(private: [false, nil], id: (cursor + 1)..upper)
      .where.not(dependency_job_id: nil).order(:id).limit(2000).pluck(:id, :dependency_job_id)
    if rows.any?
      cooldowns = REDIS.mget(*rows.map { |_, job| dependency_recovery_key(job) })
      schedule_dependency_sweep(rows.zip(cooldowns).filter_map { |(id, job), skip| [id, false, job] unless skip })
    end
    scanned = rows.size == 2000 ? rows.last.first : upper
    REDIS.set(key, scanned >= last_id ? 0 : scanned)
  end

  def self.dependency_recovery_key(job)
    "repositories:dependency_recovery:#{job}"
  end

  def self.schedule_dependency_sweep(args)
    return if args.empty?

    start = Time.now.to_f
    interval = 15.minutes.to_f / args.size
    Sidekiq::Client.push_bulk(
      'class' => ParseDependenciesWorker,
      'args' => args,
      'at' => args.each_index.map { |i| start + i * interval }
    )
  end

  def self.download_tags_async
    return if Sidekiq::Queue.new("tags").size > 5_000
    Repository.where(fork: false, status: nil)
      .order("tags_last_synced_at ASC nulls first")
      .limit(5_000)
      .select("id")
      .each(&:download_tags_async)
  end

  def self.update_metadata_files_async
    return if Sidekiq::Queue.new("default").size > 10_000
    Repository.where(status: nil, fork: false)
      .where("length(metadata::text) = 2")
      .limit(5_000)
      .select("id")
      .each(&:update_metadata_files_async)
  end

  def sync_owner
    return if owner_record&.hidden?
    host.sync_owner(owner) if owner_record.nil?
  end

  def sync_owner_async
    return if owner_record&.hidden?
    host.sync_owner_async(owner) if owner_record.nil?
  end

  def has_scorecard?
    Scorecard.exists?(repository_id: id)
  end

  def recently_synced?
    last_synced_at.present? && last_synced_at > SYNC_FRESHNESS.ago
  end

  def inactive_sync_due?
    !fork? && !archived? && !recently_synced?
  end

  def owner_record
    @owner_record ||= host.owners.find_by("lower(login) = ?", owner.downcase)
  end

  def owner
    read_attribute(:owner) || full_name.split("/").first
  end

  def to_s
    full_name
  end

  def to_param
    full_name
  end

  def id_or_name
    uuid || full_name
  end

  def subgroups
    return [] if full_name.split("/").size < 3
    full_name.split("/")[1..-2]
  end

  def project_slug
    full_name.split("/").last
  end

  def project_name
    full_name.split("/")[1..-1].join("/")
  end

  def mark_removed
    return if status == 'Removed'

    update_column(:status, 'Removed')
    UpdateRepositoryWorker.perform_in(1.day, id, true)
  end

  def assign_host_attributes(attributes)
    self.status = nil if status == 'Removed'
    assign_attributes(attributes)
  end

  def sync(force: false)
    return if !force && recently_synced?
    return if host.nil?
    return if owner_record&.hidden?

    host.host_instance.update_from_host(self)
  end

  def add_previous_name(name)
    name = name.to_s.downcase
    return if name.blank? || name == full_name.to_s.downcase
    self.previous_names = (previous_names + [name]).uniq
  end

  def save_previous_names(names = previous_names - previous_names_before_last_save.to_a)
    rows = (names.map(&:downcase) - [full_name.to_s.downcase]).map do |name|
      { host_id: host_id, repository_id: id, full_name: name }
    end
    RepositoryPreviousName.upsert_all(rows, unique_by: [:host_id, :full_name]) if rows.any?
  end

  def sync_async(force = false)
    # forced refreshes are user requests, keep them out of the default backlog
    UpdateRepositoryWorker.set(queue: force ? :critical : :default).perform_async(id, force)
  end

  def html_url
    host.html_url(self)
  end

  def download_url(branch = default_branch, kind = "branch")
    host.download_url(self, branch, kind)
  end

  def icon_url(size = nil)
    host.avatar_url(self, size)
  end

  def blob_url(sha = nil)
    sha ||= default_branch
    host.blob_url(self, sha)
  end

  def dependency_parse_args
    dependency_job_id ? [id, false, dependency_job_id] : [id]
  end

  def parse_dependencies_async
    ParseDependenciesWorker.perform_async(*dependency_parse_args)
  end

  def parse_dependencies(fresh: false, metadata_push: nil, &on_pending)
    connection = ecosystem_connection(PARSER_DOMAIN)
    # Retire the old job before posting so a concurrent poll cannot apply its results.
    with_lock { update_column(:dependency_job_id, nil) if dependency_job_id } if fresh
    response = connection.get("/api/v1/jobs/#{dependency_job_id}") if dependency_job_id
    if response&.status == 404
      # A sweep and a regular poll can discover the same expired job.
      key = Repository.dependency_recovery_key(dependency_job_id)
      acquired = REDIS.set(key, 1, nx: true, ex: 5.minutes.to_i)
      return :deferred unless acquired

      recovery = recover_expired_dependency_job
      return :deferred unless recovery == :ready
      response = nil
    end
    response ||= connection.post("/api/v1/jobs?url=#{CGI.escape(download_url)}") do |request|
      secret = ENV["PARSER_TREE_SECRET"].presence
      if secret && host.kind.casecmp?("github") && !private? && status != "Removed"
        timestamp = Time.now.to_i
        signature = OpenSSL::HMAC.hexdigest("SHA256", secret, "job:#{id}:#{timestamp}:#{download_url}")
        request.headers["X-Repository-Tree"] = "#{id}:#{timestamp}:#{signature}"
      end
    end

    if response.status == 502
      Appsignal.increment_counter('parser_bad_gateway', 1)
      raise ParserBadGateway, "Parser returned HTTP 502"
    end
    if [408, 429].include?(response.status) || response.status >= 500
      raise Faraday::ServerError, "Parser returned HTTP #{response.status}"
    end
    payload = response.success? ? Oj.load(response.body) : { "status" => "error" }
    record_dependency_parsing(payload, metadata_push, &on_pending)
  ensure
    if acquired
      recovery == :inconclusive ? REDIS.expire(key, 1.day.to_i) : REDIS.del(key)
    end
  end

  def recover_expired_dependency_job
    expired = dependency_job_id
    current = Repository.find_by(id: id, dependency_job_id: expired)
    return :superseded unless current

    current.sync unless current.status == 'Removed' || current.private?
    return :superseded unless reload.dependency_job_id == expired
    @owner_record = nil

    if status == 'Removed' || private? || !host || owner_record&.hidden?
      Repository.where(id: id, dependency_job_id: expired).update_all(dependency_job_id: nil)
      return :unavailable
    end

    recently_synced? ? :ready : :inconclusive
  rescue Faraday::TimeoutError, Faraday::ConnectionFailed, Faraday::SSLError => error
    Rails.logger.info("Dependency recovery deferred for one day repository_id=#{id} host_id=#{host_id} error=#{error.class}")
    :inconclusive
  end

  def record_dependency_parsing(json, metadata_push = nil)
    expected_job = dependency_job_id
    queued = false
    result = with_lock do
      # A different worker may have replaced this job during the HTTP request.
      next unless dependency_job_id == expected_job

      outcome = apply_dependency_result(json, metadata_push)
      if outcome != :pending
        metadata_push ||= metadata&.dig('pending_metadata_push')
        if metadata_push && metadata_push == pushed_at&.iso8601(6)
          paths = json.dig('results', 'metadata_paths') if outcome == :complete && json['url'] == download_url
          # Roll back retiring the Parser job if Redis cannot accept the refresh.
          queued = UpdateMetadataFilesWorker.perform_async(id, paths, metadata_push)
          raise 'Metadata refresh was not queued' unless queued
        end
      end
      outcome
    end
    if result == :malformed
      Rails.error.report(ArgumentError.new("Invalid Parser manifests"), handled: true, context: { repository_id: id })
    end
    if [:failed, :malformed].include?(result) && dependencies_parsed_at.nil?
      REDIS.set("repositories:dependency_failure:#{id}", "1", ex: 1.day.to_i)
    end
    return :metadata_queued if queued
    return unless result == :pending

    delay = expected_job == dependency_job_id ? 10.minutes : 30.seconds
    block_given? ? yield(delay) : ParseDependenciesWorker.perform_in(delay, *dependency_parse_args)
    :metadata_queued if metadata_push
  end

  def apply_dependency_result(json, metadata_push)
    case json.fetch("status")
    when "error"
      update_column(:dependency_job_id, nil)
      return :failed
    when "complete"
      files = json["results"].is_a?(Hash) && json["results"]["manifests"]
      manifests = files.map(&:with_indifferent_access) if files.is_a?(Array) && files.all?(Hash)
      unless manifests&.all? { |file| file[:path].present? && (file[:ecosystem] || file[:platform]).present? }
        update_column(:dependency_job_id, nil)
        return :malformed
      end
      changed = usage_updated_at.nil?
      parsed = manifests.select { |file| file[:success] != false && file[:dependencies].is_a?(Array) }
      changed = sync_manifests(parsed) || changed
      changed = delete_old_manifests(manifests).to_i.positive? || changed
      now = Time.current
      attributes = {dependency_job_id: nil}
      attributes[:dependencies_parsed_at] = now if parsed.size == manifests.size
      attributes[:usage_updated_at] = now if changed
      update!(attributes)
      return :failed if parsed.size != manifests.size
      :complete
    else
      job_id = json.fetch("id")
      if metadata_push
        update_columns(dependency_job_id: job_id, metadata: metadata.merge('pending_metadata_push' => metadata_push))
      elsif dependency_job_id != job_id
        update_column(:dependency_job_id, job_id)
      end
      :pending
    end
  end

  def enqueue_usage_update
    return unless RepositoryUsage.writes_enabled?(id)
    return if usage_count_generation == RepositoryUsage.generation && usage_last_calculated && (!usage_updated_at || usage_updated_at == usage_last_calculated)

    RepositoryUsageWorker.perform_async(id)
  end

  def manifest_key(file)
    attributes = { ecosystem: file[:platform] || file[:ecosystem], kind: file[:kind], filepath: file[:path], sha: file[:sha] }
    attributes.to_h { |field, value| [field, Manifest.type_for_attribute(field.to_s).cast(value)] }
  end

  def sync_manifests(files)
    return false if files.empty?

    known = manifests.reload.index_by { |m| m.slice(:ecosystem, :kind, :filepath, :sha).symbolize_keys }
    changed = false
    files.each_slice(10) do |batch|
      pending = batch.filter_map do |file|
        key = manifest_key(file)
        manifest = known[key]
        next if manifest && manifest.sha.present?

        unless manifest
          manifest = known[key] = manifests.create!(key)
          changed = true
        end
        [manifest, file[:dependencies]]
      end

      next if pending.empty?

      existing = Manifest.dependency_rows(pending.map { |m, _| m.id })
      pending.each do |manifest, entries|
        # A repeated file must see the preceding write in this batch.
        rows = existing.delete(manifest.id)
        changed = manifest.sync_dependencies(entries, id, existing: rows) || changed
      end
    end
    changed
  end

  def delete_old_manifests(new_manifests)
    new_keys = new_manifests.to_set { |file| manifest_key(file).values_at(:ecosystem, :filepath) }
    keep_ids = manifests.latest.select { |m| new_keys.include?([m.ecosystem, m.filepath]) }.map(&:id)
    delete_ids = manifests.where.not(id: keep_ids).pluck(:id)
    return if delete_ids.empty?

    Dependency.where(manifest_id: delete_ids).delete_all
    Manifest.where(id: delete_ids).delete_all
  end

  def latest_tag
    @latest_tag ||= tags.order("published_at desc nulls last").first
  end

  def set_latest_tag_published_at
    self.latest_tag_published_at = (latest_tag.try(:published_at).presence || updated_at)
  end

  def set_latest_tag_name
    self.latest_tag_name = latest_tag.try(:name)
  end

  def self.sync_extra_details_async
    Repository.where(files_changed: true, fork: false).limit(600).order("pushed_at asc").select("id").each(&:sync_extra_details_async)
  end

  def sync_extra_details_async
    SyncExtraDetailsWorker.perform_async(id)
  end

  def parse_dependencies_for_sync(metadata_push: nil)
    parse_dependencies(metadata_push: metadata_push)
  rescue Faraday::ServerError, Faraday::TimeoutError, Faraday::ConnectionFailed
    parse_dependencies_async
  end

  def sync_extra_details(force: false)
    return if owner_record&.hidden?
    return if fork? && !force
    return unless files_changed? || force
    if pushed_at.present? || force
      parsed_since_push = pushed_at && dependencies_parsed_at && dependencies_parsed_at > pushed_at
      unless parsed_since_push
        metadata_push = pushed_at.iso8601(6) if !force && !dependency_job_id && archive_metadata?
        result = parse_dependencies_for_sync(metadata_push: metadata_push)
      end
      return if result != :metadata_queued && update_metadata_files == :superseded
      if force || !host.kind.casecmp?('github')
        begin
          download_tags
        rescue Hosts::Gitlab::TagChallenge
          download_tags_async
        end
      elsif tags_last_synced_at.nil? || tags_last_synced_at <= GithubTagChecks::INTERVAL.ago
        GithubTagChecks.enqueue(id)
      end
      parse_dependencies_for_sync if parsed_since_push && dependency_job_id.present?
      sync_scorecard_async
      # sync_commit_stats
    end
    update(files_changed: false)
  end

  def get_file_contents(path)
    host.get_file_contents(self, path)
  end

  def get_file_list(&)
    host.get_file_list(self, &)
  end

  def download_tags(&)
    tags_result = host.download_tags(self, &)
    unless tags_result == :no_releases
      releases_result = host.download_releases(self)
      cleanup_duplicate_releases
    end
    update_columns(tags_last_synced_at: Time.current) if tags_result && releases_result != :failed
  end

  def download_releases
    host.download_releases(self)
  end

  def download_tags_async
    DownloadTagsWorker.perform_async(id)
  end

  def archive_list
    Oj.load(Faraday.get(archive_list_url).body)
  rescue
    []
  end

  def archive_contents(path)
    Oj.load(Faraday.get(archive_contents_url(path)).body)
  rescue
    {}
  end

  def archive_list_url
    "#{ARCHIVES_DOMAIN}/api/v1/archives/list?url=#{CGI.escape(download_url)}"
  end

  def archive_contents_url(path)
    "#{ARCHIVES_DOMAIN}/api/v1/archives/contents?url=#{CGI.escape(download_url)}&path=#{path}"
  end

  def archive_basename
    default_branch
  end

  def package_usages
    PackageUsage.host(host.name).repo_uuid(uuid)
  end

  def archive_metadata?
    metadata&.dig('has_gitattributes') == false && host.kind.casecmp?('github') &&
      metadata['gitattributes_checked_at'].to_s > 30.days.ago.utc.iso8601
  end

  def usable_metadata_paths?(paths)
    return false unless archive_metadata? && paths.is_a?(Array) && paths.any?
    return false unless paths.all? { |path| path.is_a?(String) && path.present? }
    return false if has_attributes_file?(paths)

    (metadata['files'].to_h.values.compact - paths).empty?
  end

  def has_attributes_file?(paths)
    paths.any? { |path| path == '.gitattributes' || path.end_with?('/.gitattributes') }
  end

  def fetch_metadata_files_list(paths = nil, &)
    file_list = paths || get_file_list(&)
    return if file_list.blank?
    {
      readme: find_readme_file(file_list),
      changelog: file_list.find { |file| file.match(/^CHANGE|^HISTORY|^NEWS/i) },
      contributing: file_list.find { |file| file.match(/^(docs\/)?(\.github\/)?(\.gitlab\/)?CONTRIBUTING/i) },
      funding: file_list.find { |file| file.match(/^(docs\/)?(\.github\/)?(\.gitlab\/)?FUNDING\.(ya?ml|json)/i)},
      license: file_list.find { |file| file.match(/^LICENSE|^COPYING|^MIT-LICENSE/i) },
      code_of_conduct: file_list.find { |file| file.match(/^(docs\/)?(\.github\/)?(\.gitlab\/)?CODE[-_]OF[-_]CONDUCT/i) },
      threat_model: file_list.find { |file| file.match(/^THREAT[-_]MODEL/i) },
      audit: file_list.find { |file| file.match(/^AUDIT/i) },
      citation: file_list.find { |file| file.match(/^CITATION/i) },
      codeowners: file_list.find { |file| file.match(/^(docs\/)?(\.github\/)?(\.gitlab\/)?CODEOWNERS/i) },
      security: file_list.find { |file| file.match(/^(docs\/)?(\.github\/)?(\.gitlab\/)?SECURITY/i) },
      accessibility: file_list.find { |file| file.match(/^(docs\/)?(\.github\/)?(\.gitlab\/)?ACCESSIBILITY/i) },
      support: file_list.find { |file| file.match(/^(docs\/)?(\.github\/)?(\.gitlab\/)?SUPPORT/i) },
      governance: file_list.find { |file| file.match(/^(docs\/)?(\.github\/)?(\.gitlab\/)?GOVERNANCE/i) },
      roadmap: file_list.find { |file| file.match(/^(docs\/)?(\.github\/)?(\.gitlab\/)?ROADMAP/i) },
      authors: file_list.find { |file| file.match(/^AUTHORS/i) },
      dei: file_list.find { |file| file.match(/^(docs\/)?(\.github\/)?(\.gitlab\/)?DEI/i) },
      publiccode: file_list.find { |file| file.match(/^publiccode.ya?ml/i) },
      codemeta: file_list.find { |file| file.match(/^codemeta.json/i) },
      zenodo: file_list.find { |file| file.match(/^.zenodo.json/i) },
      notice: file_list.find { |file| file.match(/^(docs\/)?(\.github\/)?(\.gitlab\/)?NOTICE(?:\.(md|txt))?$/i) },
      maintainers: file_list.find { |file| file.match(/^(docs\/)?(\.github\/)?(\.gitlab\/)?MAINTAINERS(?:\.(md|txt))?$/i) },
      copyright: file_list.find { |file| file.match(/^COPYRIGHT(?:\.(md|txt))?$/i) },
      agents: file_list.find { |file| file.match(/^(docs\/)?(\.github\/)?(\.gitlab\/)?AGENTS\.md$/i) },
      claude: file_list.find { |file| file.match(/^(docs\/)?(\.github\/)?(\.gitlab\/)?CLAUDE\.md$/i) },
      gemini: file_list.find { |file| file.match(/^(docs\/)?(\.github\/)?(\.gitlab\/)?GEMINI\.md$/i) },
      cursor: file_list.find { |file| file.match(/^\.cursorrules$|^\.cursor\/rules\//i) },
      copilot: file_list.find { |file| file.match(/^\.github\/copilot-instructions\.md$/i) },
      dco: file_list.find { |file| file.match(/^(docs\/)?(\.github\/)?(\.gitlab\/)?DCO(?:\.(md|txt))?$/i) },
      cla: file_list.find { |file| file.match(/^(docs\/)?(\.github\/)?(\.gitlab\/)?(CLA|CONTRIBUTOR[-_ ]LICENSE[-_ ]AGREEMENT)(?:\.(md|txt))?$/i) },
      disclosure: file_list.find { |file| file.match(/^DISCLOSURE(?:\.(md|txt))?$/i) }
    }
  end

  def update_metadata_files_async
    UpdateMetadataFilesWorker.perform_async(id)
  end

  def find_readme_file(file_list)
    extensions = %w[.md .markdown .mdown .mkdn .rst .txt .rdoc .org .adoc .asciidoc]
    file_list.select { |file| file.match?(/\A(?:docs\/|\.github\/|\.gitlab\/)?README[^\/]*\z/i) }
      .min_by do |file|
        name = File.basename(file).downcase
        canonical = name == 'readme' || extensions.any? { |extension| name == "readme#{extension}" }
        [canonical ? 0 : 1, file.count('/'), extensions.index(File.extname(name)) || extensions.length, file.downcase, file]
      end
  end

  def update_metadata_files(paths = nil)
    expected_push = pushed_at
    pending_push = metadata['pending_metadata_push']
    tree_check = {}
    metadata_files = fetch_metadata_files_list(paths) do |files, truncated|
      if truncated == false
        tree_check['has_gitattributes'] = has_attributes_file?(files)
        tree_check['gitattributes_checked_at'] = Time.current.utc.iso8601
      else
        tree_check = nil
      end
    end
    return unless metadata_files || tree_check.nil?

    funding = fetch_funding(metadata_files[:funding]) if metadata_files
    with_lock do
      next :superseded unless pushed_at == expected_push

      if tree_check
        metadata.merge!(tree_check)
      else
        metadata.except!('has_gitattributes', 'gitattributes_checked_at')
      end
      if metadata_files
        metadata.delete('pending_metadata_push') if metadata['pending_metadata_push'] == pending_push
        previous_metadata = metadata.deep_stringify_keys
        metadata['files'] = metadata_files
        metadata.merge!(funding) if funding
      end
      save!
      ping_packages_async if metadata_files && metadata.deep_stringify_keys != previous_metadata
    end
  end

  def fetch_funding(path)
    inherited = related_dot_github_repo&.metadata&.dig('funding')
    return { 'funding' => inherited } if inherited.present?
    return if path.blank?

    file = get_file_contents(path)
    return if file.blank?

    funding = if path.end_with?('.json')
      transform_funding_json(Oj.load(file[:content]))
    else
      YAML.load(file[:content])
    end
    { 'funding' => funding }
  rescue
    nil # invalid yaml or json
  end

  def transform_funding_json(funding_json)
    return {} unless funding_json.is_a?(Hash)

    # Handle fundingjson.org schema
    if funding_json["channels"].is_a?(Array)
      urls = funding_json["channels"].map do |channel|
        channel["address"] if channel.is_a?(Hash)
      end.compact.select { |addr| addr.is_a?(String) && addr.start_with?("http") }
      return urls.any? ? { "custom" => urls } : {}
    end

    # For other schemas (like drips network), return empty hash
    # We can't convert these to funding links in a meaningful way
    {}
  end

  def related_dot_github_repo
    return nil if project_name == ".github"
    host.find_repository("#{owner}/.github")
  end

  def funding_links
    (repo_funding_links + owner_funding_links).uniq
  end

  def owner_funding_links
    owner_record.try(:funding_links) || []
  end

  def repo_funding_links
    return [] if metadata.blank? || metadata["funding"].blank?
    return [] unless metadata["funding"].is_a?(Hash)
    metadata["funding"].map do |key, v|
      next if v.blank?
      case key
      when "github"
        Array(v).map { |username| "https://github.com/sponsors/#{username}" }
      when "tidelift"
        "https://tidelift.com/funding/github/#{v}"
      when "community_bridge"
        "https://funding.communitybridge.org/projects/#{v}"
      when "issuehunt"
        "https://issuehunt.io/r/#{v}"
      when "open_collective"
        "https://opencollective.com/#{v}"
      when "ko_fi"
        "https://ko-fi.com/#{v}"
      when "liberapay"
        "https://liberapay.com/#{v}"
      when "custom"
        v
      when "otechie"
        "https://otechie.com/#{v}"
      when "patreon"
        "https://patreon.com/#{v}"
      when "polar"
        "https://polar.sh/#{v}"
      when "buy_me_a_coffee"
        "https://buymeacoffee.com/#{v}"
      when 'thanks_dev'
        "https://thanks.dev/#{v}"
      else
        v
      end
    end.flatten.compact
  end

  def ping_packages_async
    self.class.current_transaction.after_commit { PackagePings.enqueue(id) }
  end

  def ping_packages
    ecosystem_connection(PACKAGES_DOMAIN).get('/api/v1/packages/ping', repository_url: html_url, repository_id: id)
  end

  def commits_url
    "#{COMMITS_DOMAIN}/hosts/#{host.name}/repositories/#{full_name}"
  end

  def commits_api_url
    "#{COMMITS_DOMAIN}/api/v1/hosts/#{host.name}/repositories/#{full_name}"
  end

  def sync_commit_stats
    url_path = commits_api_url.gsub(COMMITS_DOMAIN, '')
    response = ecosystem_connection(COMMITS_DOMAIN).get(url_path)
    return if response.status != 200
    stats = Oj.load(response.body)
    return if stats.blank?
    return if stats["total_commits"].nil?
    self.commit_stats = stats.slice("total_commits", "total_committers", "mean_commits", "dds", "last_synced_commit")
    save
  end

  def sync_commit_stats_async
    SyncCommitStatsWorker.set(queue: :critical).perform_async(id)
  end

  def self.parse_dependencies_for_github_actions_tags
    repo_names = github_actions_package_names
    return nil unless repo_names

    host = Host.find_by_name("GitHub")

    include_subdirectories = ENV['GITHUB_ACTIONS_INCLUDE_SUBDIRECTORIES'] == 'true'
    names = repo_names.lazy.filter_map do |name|
      owner, repo, path = name.delete_suffix('/').split('/', 3)
      next if path && !include_subdirectories

      "#{owner}/#{repo}" if repo
    end.uniq(&:downcase)
    repositories = names.filter_map do |name|
      repo = host.find_repository(name)
      host.sync_repository_async(name) unless repo
      repo
    end

    cutoff = 12.hours.ago
    throttled = false
    repositories.uniq(&:id).each_slice(Hosts::Github::TAG_BATCH_SIZE) do |batch|
      unless throttled
        due = batch.reject { |repo| repo.tags_last_synced_at && repo.tags_last_synced_at > cutoff }
        begin
          host.host_instance.download_tag_batch(due) do |repo, error|
            repo.download_tags unless error == 'NOT_FOUND'
          end
        rescue GithubRateLimitUnavailable
          throttled = true
        end
      end
      Tag.where(repository_id: batch.map(&:id), dependencies_parsed_at: nil).find_each(&:parse_dependencies_async)
    end
  end

  def self.github_actions_package_names
    conn = ecosystem_connection(PACKAGES_DOMAIN)
    path = "/api/v1/registries/github%20actions/package_names?per_page=10000&sort=name&order=asc"
    repo_names = Set.new

    loop do
      response = conn.get(path)
      return nil unless response.success?

      names = response.body.is_a?(String) ? Oj.load(response.body) : response.body
      repo_names.merge(names)

      next_path = parse_link_header(response.headers)["next"]
      break unless next_path.present?

      path = next_path.gsub(PACKAGES_DOMAIN, '')
    end

    repo_names
  end

  def self.parse_link_header(headers)
    return {} unless headers["Link"].present?

    links = headers["Link"].split(",").map do |link|
      url, rel = link.split(";")
      url = url[/<(.*)>/, 1]
      rel = rel[/rel="(.*)"/, 1]
      [rel, url]
    end

    Hash[links]
  end

  # SET LOCAL ends with the transaction; a session SET would leak to other clients through pgbouncer.
  def destroy_without_statement_timeout!
    transaction do
      self.class.connection.execute("SET LOCAL statement_timeout = 0")
      destroy!
    end
  end

  def delete_tag_manifests
    tag_manifest_ids = Manifest.where(tag_id: tags.select(:id)).select(:id)
    Dependency.where(manifest_id: tag_manifest_ids).delete_all
    Manifest.where(id: tag_manifest_ids).delete_all
  end

  def cleanup_duplicate_releases
    releases.group(:uuid).having("count(*) > 1").count.each do |uuid, count|
      releases.where(uuid: uuid).order("created_at desc").offset(1).each(&:destroy)
    end
  end

  def link_releases_to_tags(tag_names: nil, now: Time.current)
    conditions = "releases.repository_id = :id AND tags.repository_id = :id AND tags.name = releases.tag_name AND releases.tag_id IS NULL"
    conditions += " AND tags.name IN (:tag_names)" if tag_names
    sql = Release.sanitize_sql([
      "UPDATE releases SET tag_id = tags.id, updated_at = :now FROM tags WHERE #{conditions} RETURNING tags.id",
      { id: id, tag_names: tag_names, now: now }
    ])
    linked_tag_ids = Release.connection.select_values(sql)
    tags.where(id: linked_tag_ids.uniq).update_all(updated_at: now) if linked_tag_ids.any?

    linked_tag_ids.size
  end

  def purl
    @purl ||= PackageURL.new(
      type: host.host_instance.purl_type,
      namespace: owner,
      name: project_slug
    ).to_s
  end
  
  def dependency_purl(dep, version: nil)
    Purl.from_ecosystem(dep.ecosystem, dep.package_name, version: version).to_s
  rescue Purl::Error
    nil
  end

  def sbom
    {
      bomFormat: "CycloneDX",
      specVersion: "1.5",
      version: 1,
      serialNumber: "urn:uuid:#{SecureRandom.uuid}",
      metadata: {
        timestamp: Time.now.utc.iso8601,
        tools: [
          {
            vendor: "Ecosystems",
            name: "Ecosystems SBOM Generator"
          }
        ],
        component: {
          type: "application",
          name: full_name
        }
      },
      components: manifests.includes(:dependencies).flat_map do |manifest|
        manifest.dependencies.map do |dep|
          # requirements is a range outside lockfiles
          version = manifest.lockfile? ? dep.requirements : nil
          {
            type: "library",
            name: dep.package_name,
            version: version,
            purl: dependency_purl(dep, version: version),
            properties: [
              {
                name: "filePath",
                value: manifest.filepath
              }
            ]
          }.compact
        end
      end.uniq
    }
  end

  def owner_hidden?
    return false if owner.blank?
    owner_record&.hidden? == true
  end

  def has_blocked_topic?
    return false if topics.blank?
    return false if self.class.blocked_topics.empty?

    (topics & self.class.blocked_topics).any?
  end

  def sync_scorecard
    return unless Scorecard.sync_enabled?
    Scorecard.lookup(self)
  end

  def sync_scorecard_async
    return unless Scorecard.sync_enabled?
    SyncScorecardWorker.perform_async(id)
  end
end
