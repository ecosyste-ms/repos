module GithubRateLimitRetry
  extend ActiveSupport::Concern

  JITTER = 30

  included do
    sidekiq_retry_in do |_count, exception|
      case exception
      when CodebergRateLimitUnavailable then exception.retry_after + rand(JITTER)
      when GithubRateLimitUnavailable then exception.retry_after + rand(JITTER)
      when GitlabRateLimit::TooManyRequests
        exception.retry_after + rand(GitlabRateLimit::JITTER)
      end
    end
  end
end
