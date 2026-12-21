module Hosts
  class Forgejo < Gitea
    
    def icon
      'forgejo'
    end
    
    def api_client
      Faraday.new(@host.url, request: {timeout: 30}) do |conn|
        conn.request :authorization, :bearer, REDIS.get("forgejo_token:#{@host.id}")
        if @host.url.start_with?('https://codeberg.org')
          conn.use CodebergRateLimitMiddleware, @host.id
        end
        conn.response :json        
      end
    end
  end
end