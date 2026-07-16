SolidLoop::Engine.routes.draw do
  root to: "dashboard#index", as: :dashboard

  get "dashboard", to: "dashboard#index"
  get "dashboard/stats", to: "dashboard#stats", as: :dashboard_stats

  resources :loops, only: %i[index show] do
    member do
      patch :observe
      patch :freeze
      patch :unfreeze
      patch :force_stop
    end
  end

  resources :messages, only: %i[index show]
  resources :tool_calls, only: %i[index show]
  resources :mcp_sessions, only: %i[index show] do
    member do
      get :inspector
      post :run_tool
    end
  end
  resources :mcp_tools, only: %i[index show]
  resources :mcp_inbound_sessions, only: %i[index show]
  resources :events, only: %i[index show]
end
