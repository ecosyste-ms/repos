require 'sidekiq_unique_jobs/web'
require 'sidekiq/web'

Sidekiq::Web.use Rack::Auth::Basic do |username, password|
  ActiveSupport::SecurityUtils.secure_compare(::Digest::SHA256.hexdigest(username), ::Digest::SHA256.hexdigest(ENV["SIDEKIQ_USERNAME"])) &
    ActiveSupport::SecurityUtils.secure_compare(::Digest::SHA256.hexdigest(password), ::Digest::SHA256.hexdigest(ENV["SIDEKIQ_PASSWORD"]))
end if Rails.env.production?

Rails.application.routes.draw do
  namespace :internal do
    resources :github_trees, only: :show, constraints: { id: /[0-9]+/ }
  end

  mount Rswag::Ui::Engine => '/docs'
  mount Rswag::Api::Engine => '/docs'
  
  mount Sidekiq::Web => "/sidekiq"
  mount PgHero::Engine, at: "pghero"

  concern :importance_routes do
    get 'importance', to: 'importance#index', as: :importance
    get 'importance/:host_id/:id', to: 'importance#show', as: :repository_importance,
      constraints: { host_id: %r{[^/]+}, id: /.+/ }
  end

  namespace :api, :defaults => {:format => :json} do
    namespace :v1 do
      resources :topics, only: [:index, :show], constraints: { id: /.*/ }
      concerns :importance_routes
      %w[critical interesting top].each do |group|
        get "importance/#{group}", to: 'importance#index', group: group, as: "#{group}_importance"
      end

      get 'requirements/:ecosystem/:name', to: 'usage#requirements', as: :usage_requirements, constraints: { name: /.+/ }
      get 'usage', to: 'usage#index', as: :usage_index
      get 'usage/:ecosystem', to: 'usage#ecosystem', as: :ecosystem_usage
      get 'usage/:ecosystem/:name/dependencies', to: 'dependencies#index', as: :usage_dependencies, constraints: { name: /.*/ }
      get 'usage/:ecosystem/:name/dependent_repositories', to: 'usage#dependent_repositories', as: :usage_dependent_repositories, constraints: { name: /.*/ }, defaults: { format: :json }
      get 'usage/:ecosystem/:name/ping', to: 'usage#ping', as: :ping_usage, constraints: { name: /.*/ }, defaults: { format: :json }
      get 'usage/:ecosystem/:name', to: 'usage#show', as: :usage, constraints: { name: /.*/ }, defaults: { format: :json }

      get 'repositories/lookup', to: 'repositories#lookup', as: :repositories_lookup
      resources :hosts, constraints: { id: /.*/ }, defaults: { format: :json }, only: [:index, :show] do
        resources :owners, only:[:index, :show] do
          collection do
            get :lookup
            get :sponsors_logins
            get :names
          end
          member do
            get :repositories
            get :ping
          end
        end
        resources :repositories, constraints: { id: /.*/ }, defaults: { format: :json }, only: [:index, :show] do
          resources :tags, only: [:index, :show] do
            resources :manifests, only: [:index]
          end
          resources :releases, only: [:index, :show]
          resources :manifests, only: [:index]
          member do
            get :sbom
            match :ping, via: [:get, :post]
          end
        end

        resources :topics, only: [:index, :show], constraints: { id: /.*/ }
        
        member do
          get :repository_names, to: 'repositories#names', as: :repository_names
        end
      end

      resources :package_names do
        collection do
          get :docker
          get :actions
          get :swiftpm
          get :carthage
          get :meteor
        end
      end
    end
  end

  concerns :importance_routes
  get '/usage', to: 'usage#index', as: :usage_index
  get 'usage/:ecosystem', to: 'usage#ecosystem', as: :ecosystem_usage
  get 'usage/:ecosystem/:name', to: 'usage#show', as: :usage, constraints: { name: /.*/ }, defaults: { format: :html }

  resources :hosts, constraints: { id: /.*/ }, only: [:index, :show], :defaults => {:format => :html} do
    resources :repositories, constraints: { id: /.*/ }, only: [:index, :show] do
      member do
        get :funding
        get :dependencies
        get :readme
        get :releases
        get :scorecard
      end
    end
    resources :owners, only:[:index, :show] do
      member do
        get '*subgroup', to: 'owners#subgroup', as: :subgroup, constraints: { subgroup: /.*/ }, format: :html
      end
    end
    member do
      get :topics
      get "topics/*topic", to: 'hosts#topic', as: :topic, format: false
    end

    collection do
      get 'kinds/:id', to: 'hosts#kind', as: :kind
    end
  end

  resources :topics, only: [:index, :show], constraints: { id: /.*/ }, defaults: { format: :html }

  resources :exports, only: [:index], path: 'open-data'
  
  resources :imports, only: [:index]

  get '/404', to: 'errors#not_found'
  get '/422', to: 'errors#unprocessable'
  get '/500', to: 'errors#internal'

  root "home#index"
end
