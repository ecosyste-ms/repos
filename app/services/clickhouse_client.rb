require "faraday"
require "json"
require "zlib"

class ClickhouseClient
  class Error < StandardError; end

  def self.from_env(backfill: false, max_execution_time: nil)
    prefix = backfill ? "BACKFILL_CLICKHOUSE" : "CLICKHOUSE"
    new(url: ENV.fetch("#{prefix}_URL"), database: ENV.fetch("#{prefix}_DATABASE"),
        user: ENV.fetch("#{prefix}_USER"), password: ENV.fetch("#{prefix}_PASSWORD"), backfill: backfill,
        max_execution_time: max_execution_time)
  end

  def initialize(url:, database:, user:, password:, backfill: false, max_execution_time: nil)
    @backfill = backfill
    @connection = Faraday.new(url: url) do |http|
      http.request :authorization, :basic, user, password
      http.headers["X-ClickHouse-Database"] = database
      http.params["max_execution_time"] = max_execution_time if max_execution_time
      http.options.open_timeout = 3
      http.options.timeout = backfill ? 120 : 5
    end
  end

  def query(sql, params = {})
    response = post do |request|
      request.params["readonly"] = 1
      params.each { |key, value| request.params["param_#{key}"] = value }
      request.body = "#{sql} FORMAT JSON"
    end
    JSON.parse(response).fetch("data")
  end

  def insert(sql, data)
    raise Error, "backfill credentials required" unless @backfill

    post do |request|
      request.params["query"] = sql
      request.params["date_time_input_format"] = "best_effort"
      request.params["input_format_null_as_default"] = 0
      request.params["async_insert"] = 0
      request.headers["Content-Encoding"] = "gzip"
      request.body = Zlib.gzip(data, level: 1)
    end
  end

  def post
    response = @connection.post do |request|
      request.params["wait_end_of_query"] = 1
      yield request
    end
    raise Error, "ClickHouse HTTP #{response.status}" unless response.success?

    response.body
  end
end
