class ClickhouseTopics
  ORDERS = {
    stars: "stargazers_count DESC NULLS LAST, pushed_at DESC NULLS LAST, full_name ASC NULLS LAST, id",
    updated: "updated_at DESC, id",
    id: "id DESC"
  }.freeze

  def initialize(topic, host_id: nil, fork: nil, archived: nil, client: ClickhouseClient.from_env)
    @client = client
    @params = { topic: topic, blocked: JSON.generate(Repository.blocked_topics) }
    @conditions = ["topic = {topic:String}", "NOT hasAny(labels, JSONExtract({blocked:String}, 'Array(String)'))"]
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

  def ids(sort: :stars, page: 1, per_page: 20)
    raise ArgumentError, "invalid page" unless page.is_a?(Integer) && page.positive?
    raise ArgumentError, "invalid page size" unless per_page.is_a?(Integer) && per_page.between?(1, 1000)

    rows = query("id", "ORDER BY #{ORDERS.fetch(sort)} LIMIT {size:UInt32} OFFSET {offset:UInt64}",
                 size: per_page, offset: (page - 1) * per_page)
    rows.map { |row| Integer(row.fetch("id")) }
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
