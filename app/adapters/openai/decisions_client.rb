require "faraday"
require "faraday/retry"

module Openai
  # Talks to OpenAI's Decisions API. Docs: https://developers.openai.com/api/docs/guides/decisions
  # Same ask interface and Response as Jev::Client: it takes Jev-style choice questions and answers them by name.
  class DecisionsClient
    class Error < StandardError; end

    URL = "https://api.openai.com/v1/decisions"
    MODEL = "gpt-6-luna" # The only model the Decisions API supports.
    RETRY_STATUSES = [ 429, 500, 503 ].freeze

    def initialize(api_key: AppSecrets[:openai_api_key], retry_interval: 1)
      raise Error, "Missing OpenAI API key. Add openai.api_key with bin/rails credentials:edit." if api_key.blank?

      @connection = Faraday.new(url: URL) do |f|
        f.request :authorization, "Bearer", api_key
        f.request :json
        f.request :retry, max: 2, interval: retry_interval, backoff_factor: 2, methods: %i[post], retry_statuses: RETRY_STATUSES
        f.response :json
        f.options.timeout = 60
        f.options.open_timeout = 10
      end
    end

    def ask(state:, questions:)
      response = @connection.post("", {
        model: MODEL,
        input: [ { role: "user", content: [ { type: "input_json", data: state } ] } ],
        questions: questions.map do |name, question|
          { type: "choice", name: name, instructions: question[:instructions],
            choices: question[:criteria].map { |value, description| { value: value, description: description } } }
        end
      })
      raise Error, "OpenAI Decisions returned HTTP #{response.status}: #{response.body.to_s.truncate(300)}" unless response.success?

      answers = response.body["answers"].to_a.select { |answer| answer["type"] == "choice" }.to_h do |answer|
        probabilities = answer["probabilities"].to_a.to_h { |option| [ option["value"], option["probability"] ] }
        [ answer["name"], { "choice" => answer["choice"], "probabilities" => probabilities, "confidence" => answer["confidence"] } ]
      end
      usage = response.body["usage"].to_h
      Jev::Client::Response.new(model: response.body["model"] || MODEL, answers: answers,
                                usage: { "input_tokens" => usage["input_tokens"].to_i, "output_tokens" => 0 })
    rescue Faraday::Error => e
      raise Error, "Couldn't reach OpenAI (#{e.class.name.demodulize})."
    end
  end
end
