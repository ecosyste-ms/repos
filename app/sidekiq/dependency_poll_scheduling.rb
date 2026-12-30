module DependencyPollScheduling
  def after_unlock
    return unless @poll_args

    failure = nil
    [0, 0.1, 0.5].each do |delay|
      sleep(delay) if delay.positive?
      return if self.class.perform_in(@poll_delay || 10.minutes, *@poll_args)

      # A lost Redis reply can leave a lock without a scheduled job.
      break
    rescue RedisClient::ConnectionError, ConnectionPool::TimeoutError => error
      failure = error
    end

    Rails.error.report(failure, handled: true, context: { worker: self.class.name, record_id: @poll_args.first }) if failure
  end
end
