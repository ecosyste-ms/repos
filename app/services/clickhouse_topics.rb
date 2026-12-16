class ClickhouseTopics
  class InvalidFilter < StandardError; end

  ORDERS = {
    stars: "stargazers_count DESC NULLS LAST, pushed_at DESC NULLS LAST, full_name ASC NULLS LAST, id",
    updated: "updated_at DESC, id",
    id: "id DESC"
  }.freeze

  def initialize(topic, host_id: nil, fork: nil, archived: nil, synced: false,
                 created_after: nil, updated_after: nil, client: ClickhouseClient.from_env)
    @client = client
    @params = { topic: topic, blocked: JSON.generate(Repository.blocked_topics) }
    @conditions = ["topic = {topic:String}", "NOT hasAny(labels, JSONExtract({blocked:String}, 'Array(String)'))"]
    @conditions << "last_synced_at IS NOT NULL" if synced
    { created_at: created_after, updated_at: updated_after }.each do |field, value|
      next if value.blank?

      @params[field] = Time.iso8601(value.to_s).utc.strftime("%Y-%m-%d %H:%M:%S.%6N")
      @conditions << "#{field} > {#{field}:DateTime64(6, 'UTC')}"
    rescue ArgumentError
      raise InvalidFilter
    end
    unless host_id.nil?
      @params[:host] = Integer(host_id)
      @conditions << "host_id = {host:Int32}"
    end
    { fork: fork, archived: archived }.each do |field, value|
      next if value.nil?
      raise ArgumentError, "expected a boolean for #{field}" unless [true, false].include?(value)

      @params[field] = value ? 1 : 0
      @conditions << "#{field} = {#{field}:UInt8}"
    end
  end

  def count
    Integer(query("count() AS total").first.fetch("total"))
  end

  def ids(sort: :stars, page: 1, per_page: 20, order: nil, default: :stars)
    raise ArgumentError, "invalid page" unless page.is_a?(Integer) && page.positive?
    raise ArgumentError, "invalid page size" unless per_page.is_a?(Integer) && per_page.between?(1, 1000)

    rows = query("id", "ORDER BY #{ordering(sort, order, default)} LIMIT {size:UInt32} OFFSET {offset:UInt64}",
                 size: per_page, offset: (page - 1) * per_page)
    rows.map { |row| Integer(row.fetch("id")) }
  end

  def ordering(sort, order, default)
    return ORDERS.fetch(sort) if sort.is_a?(Symbol)
    return ORDERS.fetch(default) if sort.blank? && order.blank?

    fields = sort.presence || { id: "id", updated: "updated_at", stars: "stargazers_count" }.fetch(default)
    directions = order.to_s.downcase.split(",")
    columns = fields.to_s.split(",").uniq
    raise InvalidFilter if columns.empty?

    clauses = columns.each_with_index.map do |field, index|
      direction = directions.fetch(index, "desc")
      raise InvalidFilter unless Repository.sortable_columns.key?(field) && %w[asc desc].include?(direction)

      "#{field} #{direction.upcase} NULLS LAST"
    end
    clauses << "id" unless columns.include?("id")
    clauses.join(", ")
  end

  def repositories(**options)
    page_ids = ids(**options)
    scope = Repository.where(id: page_ids, private: false).includes(:host, :scorecard)
    scope = scope.where(host_id: @params[:host]) if @params[:host]
    records = scope.where(<<~SQL).index_by(&:id)
      NOT EXISTS (
        SELECT 1 FROM owners
        WHERE owners.host_id = repositories.host_id AND owners.hidden
          AND lower(owners.login) = lower(coalesce(repositories.owner, split_part(repositories.full_name, '/', 1)))
      )
    SQL
    page_ids.filter_map { |id| records[id] }.select do |repo|
      repo.host && repo.full_name.present? && repo.owner.present? && repo.status != "Removed" &&
        repo.topics&.include?(@params[:topic]) && !repo.has_blocked_topic?
    end
  end

  def related
    rows = query("arrayJoin(labels) AS related, count() AS total", <<~SQL)
      GROUP BY related HAVING related != {topic:String}
      ORDER BY total DESC, related ASC LIMIT 100
    SQL
    rows.map { |row| [row.fetch("related"), Integer(row.fetch("total"))] }
  end

  def query(fields, suffix = "", params = {})
    @client.query("SELECT #{fields} FROM topic_repositories WHERE #{@conditions.join(' AND ')} #{suffix}",
                  @params.merge(params))
  end
end
