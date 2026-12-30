class Owner < ApplicationRecord
  belongs_to :host
  include CachedHost
  counter_culture :host, execute_after_commit: true

  validates :login, presence: true

  scope :created_after, ->(date) { where('created_at > ?', date) }
  scope :updated_after, ->(date) { where('updated_at > ?', date) }
  scope :hidden, -> { where(hidden: true) }
  scope :visible, -> { where(hidden: [false, nil]) }

  scope :kind, ->(kind) { where(kind: kind) }
  enum :kind, {:user=>"user", :organization=>"organization"}

  scope :has_sponsors_listing, -> { where("metadata->>'has_sponsors_listing' = 'true'") }

  def self.sortable_columns
    {
      'id' => 'owners.id',
      'login' => 'owners.login',
      'name' => 'owners.name',
      'kind' => 'owners.kind',
      'followers' => 'owners.followers',
      'following' => 'owners.following',
      'repositories_count' => 'owners.repositories_count',
      'total_stars' => 'owners.total_stars',
      'created_at' => 'owners.created_at',
      'updated_at' => 'owners.updated_at',
      'last_synced_at' => 'owners.last_synced_at',
    }
  end
  
  def self.sync_least_recently_synced
    owners = order('last_synced_at asc nulls first').limit(2500).pluck(:host_id, :login)
    return if owners.empty?

    start = Time.now.to_f
    interval = 10.minutes.to_f / owners.size
    Sidekiq::Client.push_bulk(
      'class' => SyncOwnerWorker,
      'args' => owners,
      'at' => owners.each_index.map { |i| start + i * interval }
    )
  end

  def self.backfill_funding(host)
    t0 = Time.now
    done = 0
    updated = 0
    write_conn = connection_pool.checkout
    begin
      host.owners.select(:id, :host_id, :login, :metadata).each_instance do |owner|
        done += 1
        if block_given? && (done == 1 || (done % 5_000).zero?)
          yield(done, updated, (done / (Time.now - t0)).round)
        end
        next if owner.metadata['funding'].present?
        repo = host.repositories.find_by('lower(full_name) = ?', "#{owner.login.downcase}/.github")
        funding = repo && repo.metadata['funding']
        if funding.present?
          write_conn.exec_update(
            "UPDATE owners SET metadata = $1 WHERE id = $2",
            "Owner.backfill_funding",
            [owner.metadata.merge('funding' => funding).to_json, owner.id]
          )
          updated += 1
        end
      end
    ensure
      connection_pool.checkin(write_conn)
    end
    [done, updated, (Time.now - t0).round]
  end

  def to_s
    name.presence || login
  end

  def to_param
    login
  end

  def repositories
    host.repositories.where(owner: login)
  end
  
  def recently_synced?
    last_synced_at.present? && last_synced_at > 1.week.ago
  end

  def sync
    return self if hidden?
    host.sync_owner(login)
  end

  def sync_async
    SyncOwnerWorker.perform_async(host_id, login)
  end

  def related_dot_github_repo
    return unless host.kind == 'github'
    @related_dot_github_repo ||= host.repositories.find_by('lower(full_name) = ?', "#{login.downcase}/.github")
  end

  def funding_links
    if yaml_funding_links
      yaml_funding_links
    else
      metadata['has_sponsors_listing'] ? ["https://github.com/sponsors/#{login}"] : []
    end
  end

  def yaml_funding_links
    return if metadata.blank? || metadata["funding"].blank?
    return [] unless metadata["funding"].is_a?(Hash)
    metadata["funding"].map do |key,v|
      next if v.blank?
      case key
      when "github"
        Array(v).map{|username| "https://github.com/sponsors/#{username}" }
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
      when 'buy_me_a_coffee'
        "https://buymeacoffee.com/#{v}"
      when 'thanks_dev'
        "https://thanks.dev/#{v}"
      else
        v
      end
    end.flatten.compact
  end

  def html_url
    "#{host.url}/#{login}"
  end

  def icon_url
    avatar_url
  end

  def update_repositories_count
    update_column(:repositories_count, fetch_repositories_count)
  end

  def update_total_stars
    update_column(:total_stars, fetch_total_stars)
  end

  def fetch_repositories_count
    repositories.size
  end

  def fetch_total_stars
    repositories.sum(:stargazers_count)
  end

  def fetch_funding
    return unless related_dot_github_repo.present?
    related_dot_github_repo.metadata['funding']
  end

  def update_funding
    funding = fetch_funding
    return if metadata['funding'] == funding
    update_column(:metadata, metadata.merge('funding' => funding))
  end

  def sync_repositories
    return if hidden?
    host.sync_owner_repositories_async(self)
  end

  def check_status
    status = Faraday.head(html_url).status
    return if status == 200
    if status == 404
      repositories.each(&:sync_async)
      destroy
    elsif [301, 302].include?(status)
      sync_async
    end
  end
end
