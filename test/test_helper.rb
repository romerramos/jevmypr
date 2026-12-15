ENV["RAILS_ENV"] ||= "test"
require_relative "../config/environment"
require "rails/test_help"
require "webmock/minitest"
require_relative "test_helpers/session_test_helper"
require_relative "test_helpers/api_stubs"

module ActiveSupport
  class TestCase
    # Run tests in parallel with specified workers
    parallelize(workers: :number_of_processors)

    # Setup all fixtures in test/fixtures/*.yml for all tests in alphabetical order.
    fixtures :all

    # The rest of the decision board answers nothing and writes no summary, so the board is Jev alone unless a
    # test stubs their votes (ApiStubs#stub_board).
    setup do
      stub_request(:post, Openai::DecisionsClient::URL).to_return(json_response({ model: "gpt-6-luna", answers: [], usage: {} }))
      stub_request(:post, Gemini::DecisionsClient::URL).to_return(json_response({ answers: {}, usage: {} }))
      stub_request(:post, Anthropic::Client::URL).to_return(json_response({}, status: 503))
    end

    # Add more helper methods to be used by all tests here...
    def json_response(body, status: 200, headers: {})
      { status: status, body: body.to_json, headers: { "Content-Type" => "application/json" }.merge(headers) }
    end

    # Tests run with a null cache store; this swaps in a real one for tests about caching.
    def with_memory_cache
      original, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
      yield
    ensure
      Rails.cache = original
    end
  end
end

WebMock.disable_net_connect!(allow_localhost: true)

# CI has no master key, so credentials are empty there. Jev calls are stubbed; any key will do.
ENV["TYPESAFE_API_KEY"] = "test-jev-api-key"
ENV["OPENAI_API_KEY"] = "test-openai-api-key"
ENV["GEMINI_API_KEY"] = "test-gemini-api-key"
ENV["CLAUDE_API_KEY"] = "test-anthropic-api-key"

ActiveSupport.on_load(:action_dispatch_integration_test) do
  setup { ActionController::Base.cache_store.clear }
end
