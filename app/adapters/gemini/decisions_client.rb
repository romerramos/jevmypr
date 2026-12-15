require "faraday"
require "faraday/retry"

module Gemini
  # Talks to Google's Decisions API with Gemini Decision 1. Docs: https://aistudio.google.com/docs/decisions-api
  # Same ask interface and Response as Jev::Client; its questions and answers already use Jev's shape.
  class DecisionsClient
    class Error < StandardError; end

    URL = "https://generativelanguage.googleapis.com/v1beta/decisions"
    MODEL = "gemini-decision-1"
    RETRY_STATUSES = [ 429, 500, 503 ].freeze

    def initialize(api_key: AppSecrets[:gemini_api_key], retry_interval: 1)
      raise Error, "Missing Gemini API key. Add gemini.api_key with bin/rails credentials:edit." if api_key.blank?

      @connection = Faraday.new(url: URL) do |f|
        f.headers["x-goog-api-key"] = api_key
        f.request :json
        f.request :retry, max: 2, interval: retry_interval, backoff_factor: 2, methods: %i[post], retry_statuses: RETRY_STATUSES
        f.response :json
        f.options.timeout = 60
        f.options.open_timeout = 10
      end
    end

    def ask(state:, questions:)
      # The docs ask for JSON as text, so its keys stay plain data.
      response = @connection.post("", { model: MODEL, input: state.to_json, questions: questions })
      raise Error, "Gemini Decisions returned HTTP #{response.status}: #{response.body.to_s.truncate(300)}" unless response.success?

      answers = response.body["answers"].to_h.select { |_name, answer| answer["type"] == "choice" }
      Jev::Client::Response.new(model: MODEL, answers: answers,
                                usage: { "input_tokens" => response.body.dig("usage", "total_input_tokens").to_i, "output_tokens" => 0 })
    rescue Faraday::Error => e
      raise Error, "Couldn't reach Gemini (#{e.class.name.demodulize})."
    end
  end
end
