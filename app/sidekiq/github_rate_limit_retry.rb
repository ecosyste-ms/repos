module GithubRateLimitRetry
  extend ActiveSupport::Concern

  JITTER = 30
  GITLAB_JITTER = 5.minutes.to_i

  included do
    sidekiq_retry_in do |_count, exception|
      case exception
      when GithubRateLimitUnavailable then exception.retry_after + rand(JITTER)
      when GitlabRateLimit::TooManyRequests, GitlabRateLimit::Deferred
        exception.retry_after + rand(GITLAB_JITTER)
      end
    end
  end
end
