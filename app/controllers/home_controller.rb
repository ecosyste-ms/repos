class HomeController < ApplicationController
  def index
    @hosts = Host.all.order('repositories_count DESC').where('repositories_count > 0')
    @feed_title = "Repository hosts"
    expires_in 1.day, public: true
    render "hosts/feed" if request.format.atom?
  end
end