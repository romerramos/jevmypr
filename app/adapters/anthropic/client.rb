require "faraday"

module Anthropic
  # Writes short texts with Claude Haiku. Docs: https://platform.claude.com/docs/en/api/messages
  #
  #   Anthropic::Client.new.write("Explain ...") # => "Two of the three judges ..."
  class Client
    class Error < StandardError; end

    URL = "https://api.anthropic.com/v1/messages"
    MODEL = "claude-haiku-5-5"

    def initialize(api_key: AppSecrets[:anthropic_api_key])
      raise Error, "Missing Anthropic API key. Add anthropic.api_key with bin/rails credentials:edit." if api_key.blank?

      @connection = Faraday.new(url: URL) do |f|
        f.headers["x-api-key"] = api_key
        f.headers["anthropic-version"] = "2023-06-01"
        f.request :json
        f.response :json
        f.options.timeout = 20
        f.options.open_timeout = 10
      end
    end

    def write(prompt, max_tokens: 200)
      # Haiku 5.5 thinks by default and would spend max_tokens before writing anything.
      response = @connection.post("", { model: MODEL, max_tokens: max_tokens, thinking: { type: "disabled" },
                                        messages: [ { role: "user", content: prompt } ] })
      raise Error, "Anthropic returned HTTP #{response.status}: #{response.body.to_s.truncate(300)}" unless response.success?

      text = response.body["content"].to_a.select { |block| block["type"] == "text" }.sum("") { |block| block["text"] }.strip
      raise Error, "Anthropic returned no text." if text.empty?

      text
    rescue Faraday::Error => e
      raise Error, "Couldn't reach Anthropic (#{e.class.name.demodulize})."
    end
  end
end
